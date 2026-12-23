mod access;
mod engine;
mod jobs;
use access::{Access, Device};
use axum::{
    extract::{DefaultBodyLimit, Multipart, Path, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{delete, get, post},
    Json, Router,
};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use engine::{Engine, EngineError, ExtraModels};
use hyper_util::{
    rt::{TokioIo, TokioTimer},
    service::TowerToHyperService,
};
use serde_json::{json, Value};
use std::{
    env, io,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    net::TcpListener,
    sync::{Mutex as AsyncMutex, Semaphore},
};
use tokio_rustls::TlsAcceptor;
use tokio_util::sync::CancellationToken;

use jobs::{Job, Jobs, Rejected};

struct Host {
    output: Mutex<()>,
    access: Mutex<Access>,
    engine: AsyncMutex<Engine>,
    jobs: Mutex<Jobs>,
    capacity: Arc<Semaphore>,
    asr: bool,
    mt: bool,
}
type Shared = Arc<Host>;
struct Error(StatusCode, String);
impl From<Rejected> for Error {
    fn from(reason: Rejected) -> Self {
        match reason {
            Rejected::Duplicate => Self(
                StatusCode::CONFLICT,
                "Request ID is already active, completed or cancelled.".into(),
            ),
            Rejected::Full => Self(
                StatusCode::TOO_MANY_REQUESTS,
                "Too many recent requests for this device.".into(),
            ),
        }
    }
}
impl From<EngineError> for Error {
    fn from(error: EngineError) -> Self {
        match error {
            EngineError::Rejected(reason) => Self(StatusCode::UNPROCESSABLE_ENTITY, reason),
            EngineError::TimedOut => Self(StatusCode::GATEWAY_TIMEOUT, "Model timed out.".into()),
            EngineError::Cancelled => {
                Self(StatusCode::SERVICE_UNAVAILABLE, "Request cancelled.".into())
            }
            EngineError::Transport(err) => Self(
                StatusCode::BAD_GATEWAY,
                format!("Model inference stopped or failed: {err}"),
            ),
        }
    }
}
impl IntoResponse for Error {
    fn into_response(self) -> Response {
        (self.0, Json(json!({"error":{"message":self.1}}))).into_response()
    }
}
fn bad(message: &str) -> Error {
    Error(StatusCode::BAD_REQUEST, message.into())
}
fn unavailable() -> Error {
    Error(
        StatusCode::SERVICE_UNAVAILABLE,
        "The requested model is unavailable.".into(),
    )
}
fn emit(host: &Host, event: Value) {
    let _out = host.output.lock().unwrap();
    println!("{event}");
}
fn device(host: &Host, headers: &HeaderMap) -> Result<Device, Error> {
    let token = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.strip_prefix("Bearer "))
        .unwrap_or("");
    host.access.lock().unwrap().authorize(token).ok_or_else(|| {
        Error(
            StatusCode::UNAUTHORIZED,
            "Pair this device or check its access token.".into(),
        )
    })
}
fn devices(host: &Host) {
    let _out = host.output.lock().unwrap();
    let access = host.access.lock().unwrap();
    let jobs = host.jobs.lock().unwrap();
    let mut list = access.devices();
    list.sort_by(|a, b| a.id.cmp(&b.id));
    let rows: Vec<Value> = list
        .into_iter()
        .map(|device| {
            let active = jobs.active.iter().filter(|((id, _), _)| id == &device.id);
            let audio = active.clone().filter(|(_, job)| job.audio).count();
            json!({"id":device.id, "name":device.name, "audio":device.audio, "text":device.text,
               "audioRequests":audio, "textRequests":active.count() - audio})
        })
        .collect();
    drop(jobs);
    drop(access);
    println!("{}", json!({"event":"devices","devices":rows}));
}
async fn pair(State(host): State<Shared>, Json(body): Json<Value>) -> Result<Json<Value>, Error> {
    let code = body["code"]
        .as_str()
        .ok_or_else(|| bad("Missing pairing code"))?;
    let name = body["name"].as_str().unwrap_or("Patter");
    let token = host
        .access
        .lock()
        .unwrap()
        .pair(code, name)
        .map_err(|_| unavailable())?
        .ok_or_else(|| {
            Error(
                StatusCode::FORBIDDEN,
                "Pairing link expired or already used.".into(),
            )
        })?;
    devices(&host);
    Ok(Json(json!({"token":token})))
}
async fn models(State(host): State<Shared>, headers: HeaderMap) -> Result<Json<Value>, Error> {
    let dev = device(&host, &headers)?;
    let mut models = vec![];
    if host.asr && dev.audio {
        models.push(json!({"id":"patter-asr","object":"model"}));
    }
    if host.mt && dev.text {
        models.push(json!({"id":"patter-mt","object":"model"}));
    }
    Ok(Json(json!({"object":"list","data":models})))
}
async fn cancel(
    State(host): State<Shared>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<StatusCode, Error> {
    let dev = device(&host, &headers)?;
    if id.is_empty() || id.len() > 128 {
        return Err(bad("Invalid request id"));
    }
    host.jobs.lock().unwrap().cancel((dev.id, id))?;
    Ok(StatusCode::NO_CONTENT)
}
async fn infer(
    host: Shared,
    device: Device,
    headers: &HeaderMap,
    mut request: Value,
) -> Result<Value, Error> {
    let permit = host.capacity.clone().try_acquire_owned().map_err(|_| {
        Error(
            StatusCode::TOO_MANY_REQUESTS,
            "Inference queue is full.".into(),
        )
    })?;
    let key = headers
        .get("x-patter-request-id")
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned)
        .unwrap_or_else(access::secret);
    if key.is_empty() || key.len() > 128 {
        return Err(bad("Invalid request id"));
    }
    request["id"] = json!(key);
    let identity = (device.id.clone(), key);
    let token = CancellationToken::new();
    {
        let access = host.access.lock().unwrap();
        if !access.devices().iter().any(|d| d.id == device.id) {
            return Err(Error(StatusCode::FORBIDDEN, "Device was revoked.".into()));
        }
        let mut jobs = host.jobs.lock().unwrap();
        jobs.start(
            identity.clone(),
            Job {
                cancellation: token.clone(),
                audio: request.get("pcm16Base64").is_some(),
            },
        )?;
    }
    devices(&host);
    // If hyper drops the HTTP request, the owned task still tears down a worker
    // blocked in GPU generation before the next device takes its slot.
    let _disconnect = token.clone().drop_guard();
    tokio::spawn(async move {
        let _permit = permit;
        let result = tokio::select! {
            biased;
            _ = token.cancelled() => Err(EngineError::Cancelled),
            mut engine = host.engine.lock() => engine.run(request, token.clone()).await
        };
        host.jobs.lock().unwrap().finish(identity);
        devices(&host);
        result
    })
    .await
    .map_err(|_| unavailable())?
    .map_err(Error::from)
}

async fn transcription(
    State(host): State<Shared>,
    headers: HeaderMap,
    mut fields: Multipart,
) -> Result<Json<Value>, Error> {
    let dev = device(&host, &headers)?;
    if !dev.audio {
        return Err(Error(
            StatusCode::FORBIDDEN,
            "Audio access is disabled.".into(),
        ));
    }
    if !host.asr {
        return Err(unavailable());
    }
    let mut source = None;
    let mut pcm = None;
    let mut model = None;
    while let Some(field) = fields
        .next_field()
        .await
        .map_err(|_| bad("Invalid multipart form"))?
    {
        match field.name() {
            Some("file") => {
                let bytes = field
                    .bytes()
                    .await
                    .map_err(|_| bad("Invalid audio upload"))?;
                pcm =
                    Some(STANDARD.encode(engine::wav_pcm(&bytes).ok_or_else(|| {
                        bad("Expected 16 kHz mono PCM16 WAV, up to 30 seconds.")
                    })?));
            }
            Some("source_id") => {
                let value = field.text().await.map_err(|_| bad("Invalid source id"))?;
                if value.len() != 64 || !value.bytes().all(|c| c.is_ascii_hexdigit()) {
                    return Err(bad("Invalid source id"));
                }
                source = Some(format!("{}:{}", dev.id, value));
            }
            Some("model") => model = Some(field.text().await.map_err(|_| bad("Invalid model"))?),
            _ => {}
        }
    }
    if model.as_deref() != Some("patter-asr") {
        return Err(bad("Unknown ASR model"));
    }
    let reply = infer(
        host,
        dev,
        &headers,
        json!({"pcm16Base64":pcm.ok_or_else(||bad("Missing audio file"))?,"sourceID":source}),
    )
    .await?;
    Ok(Json(
        json!({"text":reply["text"],"language":reply["language"],"speakerTurns":reply["speakerTurns"],"languages":reply["languages"]}),
    ))
}

fn parse_target_language<'a>(header: Option<&'a str>, instruction: &'a str) -> Option<&'a str> {
    let candidate = header.map(str::trim).filter(|s| !s.is_empty()).or_else(|| {
        let needle = b"translate into ";
        let bytes = instruction.as_bytes();
        let after_translate = if bytes.len() >= needle.len() {
            (0..=bytes.len() - needle.len())
                .rev()
                .find(|&idx| bytes[idx..idx + needle.len()].eq_ignore_ascii_case(needle))
                .and_then(|idx| instruction.get(idx + needle.len()..))
        } else {
            None
        };
        after_translate
            .or_else(|| instruction.rsplit_once(" into ").map(|(_, rest)| rest))
            .map(|rest| rest.split(['.', '\n']).next().unwrap_or("").trim())
    })?;
    (!candidate.is_empty() && candidate.len() <= 64 && !candidate.contains(char::is_control))
        .then_some(candidate)
}

async fn translation(
    State(host): State<Shared>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Result<Json<Value>, Error> {
    let dev = device(&host, &headers)?;
    if !dev.text {
        return Err(Error(
            StatusCode::FORBIDDEN,
            "Text access is disabled.".into(),
        ));
    }
    if !host.mt {
        return Err(unavailable());
    }
    if body["model"] != "patter-mt" || body["stream"] == true {
        return Err(bad("Use patter-mt with non-streaming chat completions."));
    }
    let messages = body["messages"]
        .as_array()
        .ok_or_else(|| bad("Missing messages"))?;
    let text = messages
        .last()
        .filter(|m| m["role"] == "user")
        .and_then(|m| m["content"].as_str())
        .ok_or_else(|| bad("Missing source text"))?;
    let instruction = messages
        .iter()
        .find(|m| m["role"] == "system")
        .and_then(|m| m["content"].as_str())
        .unwrap_or("");
    let header_target = headers
        .get("x-patter-target-language")
        .and_then(|h| h.to_str().ok());
    let target = parse_target_language(header_target, instruction).ok_or_else(|| {
        bad("Specify a target language in X-Patter-Target-Language or 'Translate into LANGUAGE.'.")
    })?;
    if text.is_empty() || text.len() > 65_536 {
        return Err(bad("Invalid text length"));
    }
    let required = headers
        .get("x-patter-requires-translation")
        .is_some_and(|value| value == "1");
    let reply = infer(
        host,
        dev,
        &headers,
        json!({"text":text,"targetLanguage":target,"requiresTranslation":required}),
    )
    .await?;
    Ok(Json(
        json!({"id":reply["id"],"object":"chat.completion","model":"patter-mt","choices":[{"index":0,"message":{"role":"assistant","content":reply["translation"].as_str().unwrap_or(text)},"finish_reason":"stop"}]}),
    ))
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() < 5 {
        return Err("Usage: patter-host LISTEN_ADDRESS:PORT IDENTITY_DIR WORKER ASR_MODEL_DIR MT_MODEL_DIR [--diarization DIR] [--vad DIR] [--draft-mt DIR] [--separator DIR] [--separator-3spk DIR] [--voiceprint DIR]".into());
    }
    let paths: Vec<PathBuf> = args[1..5].iter().map(PathBuf::from).collect();
    let mut extra_models = ExtraModels::default();
    let mut extra = args[5..].iter();
    while let Some(arg) = extra.next() {
        match arg.as_str() {
            "--vad" => {
                extra_models.vad = Some(PathBuf::from(extra.next().ok_or("Missing VAD path")?))
            }
            "--diarization" => {
                extra_models.diarizer =
                    Some(PathBuf::from(extra.next().ok_or("Missing diarizer path")?))
            }
            "--draft-mt" => {
                extra_models.draft_mt =
                    Some(PathBuf::from(extra.next().ok_or("Missing draft MT path")?))
            }
            "--separator" => {
                extra_models.separator =
                    Some(PathBuf::from(extra.next().ok_or("Missing separator path")?))
            }
            "--separator-3spk" => {
                extra_models.separator_3spk = Some(PathBuf::from(
                    extra.next().ok_or("Missing 3-speaker separator path")?,
                ))
            }
            "--voiceprint" => {
                extra_models.voiceprint = Some(PathBuf::from(
                    extra.next().ok_or("Missing voiceprint path")?,
                ))
            }
            path if !path.starts_with('-') && extra_models.diarizer.is_none() => {
                extra_models.diarizer = Some(PathBuf::from(path))
            }
            _ => return Err("Unknown host option".into()),
        }
    }
    let listener = TcpListener::bind(&args[0]).await?;
    // Refuse concurrent owners of the same pairing store even on different ports.
    std::fs::create_dir_all(&paths[0])?;
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(paths[0].join(".lock"))?;
    lock.try_lock()
        .map_err(|_| "Another host is using this pairing store.")?;
    let access = Access::open(&paths[0])?;
    let acceptor = TlsAcceptor::from(Arc::new(access.tls()?));
    let pin = access.fingerprint();
    let host = Arc::new(Host {
        output: Mutex::new(()),
        access: Mutex::new(access),
        engine: AsyncMutex::new(Engine::new(&paths[1], &paths[2], &paths[3], extra_models)),
        jobs: Mutex::new(Jobs::default()),
        capacity: Arc::new(Semaphore::new(6)),
        asr: paths[2].join("config.json").is_file(),
        mt: paths[3].join("config.json").is_file(),
    });
    let app = Router::new()
        .route("/v1/models", get(models))
        .route("/v1/audio/transcriptions", post(transcription))
        .route("/v1/chat/completions", post(translation))
        .route("/patter/v1/pair", post(pair))
        .route("/patter/v1/requests/{id}", delete(cancel))
        .layer(DefaultBodyLimit::max(1_100_000))
        .with_state(host.clone());
    emit(
        &host,
        json!({"event":"ready","port":listener.local_addr()?.port(),"pin":pin}),
    );
    devices(&host);
    let mut commands = BufReader::new(tokio::io::stdin()).lines();
    let mut idle = tokio::time::interval(Duration::from_secs(5));
    let connections = Arc::new(Semaphore::new(32));
    loop {
        tokio::select! {
            line = commands.next_line() => {
                let Ok(Some(line)) = line else { break };
                let Ok(command) = serde_json::from_str::<Value>(&line) else { continue };
                match command["action"].as_str() {
                    Some("invite") => {
                        let audio = command["audio"].as_bool().unwrap_or(true) && host.asr;
                        let text = command["text"].as_bool().unwrap_or(true) && host.mt;
                        let code = host.access.lock().unwrap().invite(audio,text);
                        emit(&host, json!({"event":"invite","code":code,"audio":audio,"text":text}));
                    }
                    Some("revoke") => if let Some(id) = command["id"].as_str() {
                        if host.access.lock().unwrap().revoke(id).is_ok() {
                            for ((owner,_),job) in host.jobs.lock().unwrap().active.iter() {
                                if owner == id { job.cancellation.cancel(); }
                            }
                            devices(&host);
                        }
                    },
                    Some("stop") => break,
                    _ => {}
                }
            }
            _ = idle.tick() => {
                host.jobs.lock().unwrap().expire();
                if let Ok(mut engine) = host.engine.try_lock() {
                    let elapsed = engine.last_used.elapsed();
                    engine.reclaim_if_idle(elapsed).await;
                }
            },
            connection = listener.accept() => {
                let socket = match connection {
                    Ok((socket, _)) => socket,
                    Err(err)
                        if matches!(
                            err.kind(),
                            io::ErrorKind::ConnectionAborted
                                | io::ErrorKind::ConnectionReset
                                | io::ErrorKind::Interrupted
                                | io::ErrorKind::WouldBlock
                        ) =>
                    {
                        continue;
                    }
                    Err(_) => {
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        continue;
                    }
                };
                let Ok(permit) = connections.clone().try_acquire_owned() else { continue };
                let acceptor = acceptor.clone();
                let service = TowerToHyperService::new(app.clone());
                tokio::spawn(async move {
                    let _permit = permit;
                    if let Ok(Ok(tls)) = tokio::time::timeout(Duration::from_secs(8),acceptor.accept(socket)).await {
                        let conn = hyper::server::conn::http1::Builder::new().timer(TokioTimer::new()).header_read_timeout(Duration::from_secs(10))
                            .serve_connection(TokioIo::new(tls),service);
                        let _ = tokio::time::timeout(Duration::from_secs(150),conn).await;
                    }
                });
            }
        }
    }
    for job in host.jobs.lock().unwrap().active.values() {
        job.cancellation.cancel();
    }
    host.engine.lock().await.stop().await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_target_language_prefers_header_and_handles_multiple_into_clauses() {
        assert_eq!(
            parse_target_language(
                Some("zh-Hant"),
                "Turn notes into prose. Translate into English."
            ),
            Some("zh-Hant")
        );
        assert_eq!(
            parse_target_language(None, "Turn notes into clear prose. Translate into French."),
            Some("French")
        );
        assert_eq!(
            parse_target_language(
                None,
                "You are a translator. translate into Traditional Chinese.\nDo not explain."
            ),
            Some("Traditional Chinese")
        );
        assert_eq!(parse_target_language(None, "Summarize this text."), None);
    }
}
