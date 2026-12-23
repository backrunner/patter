use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    io,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, ChildStdout, Command},
    task::JoinHandle,
};
use tokio_util::sync::CancellationToken;

const MAX_WORKER_LINE_BYTES: usize = 4 * 1024 * 1024;
const MAX_STDERR_LINES: usize = 8;

#[derive(Debug)]
pub enum EngineError {
    Cancelled,
    TimedOut,
    Rejected(String),
    Transport(io::Error),
}

#[derive(Default, Clone)]
pub struct ExtraModels {
    pub diarizer: Option<PathBuf>,
    pub vad: Option<PathBuf>,
    pub draft_mt: Option<PathBuf>,
    pub separator: Option<PathBuf>,
    pub separator_3spk: Option<PathBuf>,
    pub voiceprint: Option<PathBuf>,
}

pub struct Engine {
    executable: PathBuf,
    asr: PathBuf,
    mt: PathBuf,
    extra: ExtraModels,
    process: Option<Pipe>,
    pub last_used: std::time::Instant,
    reclaimed: bool,
}

struct Pipe {
    child: Child,
    input: ChildStdin,
    reader: BufReader<ChildStdout>,
    stderr_log: Arc<Mutex<VecDeque<String>>>,
    stderr_task: JoinHandle<()>,
}

async fn read_bounded_line(
    reader: &mut BufReader<ChildStdout>,
    limit: usize,
) -> io::Result<Option<String>> {
    let mut buf = Vec::new();
    loop {
        let available = reader.fill_buf().await?;
        if available.is_empty() {
            if buf.is_empty() {
                return Ok(None);
            }
            return String::from_utf8(buf)
                .map(Some)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e));
        }
        if let Some(pos) = available.iter().position(|&b| b == b'\n') {
            if buf.len() + pos > limit {
                reader.consume(pos + 1);
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Model worker response exceeded 4 MiB line limit",
                ));
            }
            buf.extend_from_slice(&available[..pos]);
            reader.consume(pos + 1);
            if buf.last() == Some(&b'\r') {
                buf.pop();
            }
            return String::from_utf8(buf)
                .map(Some)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e));
        }
        let len = available.len();
        if buf.len() + len > limit {
            reader.consume(len);
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Model worker response exceeded 4 MiB line limit",
            ));
        }
        buf.extend_from_slice(available);
        reader.consume(len);
    }
}

impl Engine {
    pub fn new(worker: &Path, asr: &Path, mt: &Path, extra: ExtraModels) -> Self {
        Self {
            executable: worker.into(),
            asr: asr.into(),
            mt: mt.into(),
            extra,
            process: None,
            last_used: std::time::Instant::now(),
            reclaimed: false,
        }
    }

    pub async fn stop(&mut self) {
        if let Some(mut pipe) = self.process.take() {
            pipe.stderr_task.abort();
            drop(pipe.input);
            let _ = pipe.child.kill().await;
            let _ = pipe.stderr_task.await;
        }
        self.reclaimed = false;
    }

    fn ensure_started(&mut self) -> Result<&mut Pipe, EngineError> {
        if self.process.is_none() {
            let mut command = Command::new(&self.executable);
            if let Some(diarizer) = &self.extra.diarizer {
                command.arg("--diarization").arg(diarizer);
            }
            if let Some(vad) = &self.extra.vad {
                command.arg("--vad").arg(vad);
            }
            if let Some(draft_mt) = &self.extra.draft_mt {
                command.arg("--draft-mt").arg(draft_mt);
            }
            if let Some(separator) = &self.extra.separator {
                command.arg("--separator").arg(separator);
            }
            if let Some(separator_3spk) = &self.extra.separator_3spk {
                command.arg("--separator-3spk").arg(separator_3spk);
            }
            if let Some(voiceprint) = &self.extra.voiceprint {
                command.arg("--voiceprint").arg(voiceprint);
            }
            let mut child = command
                .arg("--asr")
                .arg(&self.asr)
                .arg("--mt")
                .arg(&self.mt)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .kill_on_drop(true)
                .spawn()
                .map_err(EngineError::Transport)?;
            let stderr_log = Arc::new(Mutex::new(VecDeque::with_capacity(MAX_STDERR_LINES)));
            let log_clone = stderr_log.clone();
            let stderr = child.stderr.take().unwrap();
            let stderr_task = tokio::spawn(async move {
                let mut reader = BufReader::new(stderr);
                let mut buf = Vec::with_capacity(512);
                let push_entry = |raw: &[u8]| {
                    let text = String::from_utf8_lossy(raw);
                    let trimmed = text.trim();
                    if trimmed.is_empty() {
                        return;
                    }
                    let entry: String = trimmed.chars().take(512).collect();
                    let mut guard = log_clone.lock().unwrap();
                    if guard.len() == MAX_STDERR_LINES {
                        guard.pop_front();
                    }
                    guard.push_back(entry);
                };
                while let Ok(chunk) = reader.fill_buf().await {
                    if chunk.is_empty() {
                        if !buf.is_empty() {
                            push_entry(&buf);
                        }
                        break;
                    }
                    if let Some(pos) = chunk.iter().position(|&b| b == b'\n' || b == b'\r') {
                        let keep = 2048usize.saturating_sub(buf.len()).min(pos);
                        buf.extend_from_slice(&chunk[..keep]);
                        reader.consume(pos + 1);
                        push_entry(&buf);
                        buf.clear();
                    } else {
                        let n = chunk.len();
                        let keep = 2048usize.saturating_sub(buf.len()).min(n);
                        buf.extend_from_slice(&chunk[..keep]);
                        reader.consume(n);
                    }
                }
            });
            self.process = Some(Pipe {
                input: child.stdin.take().unwrap(),
                reader: BufReader::new(child.stdout.take().unwrap()),
                child,
                stderr_log,
                stderr_task,
            });
        }
        Ok(self.process.as_mut().unwrap())
    }

    pub async fn reclaim_if_idle(&mut self, elapsed: Duration) {
        if self.process.is_none() {
            return;
        }
        if elapsed >= Duration::from_secs(300) {
            self.stop().await;
            return;
        }
        if elapsed >= Duration::from_secs(30) && !self.reclaimed {
            let pipe = self.process.as_mut().unwrap();
            let req = json!({"id": "__patter_reclaim__", "control": "reclaim"});
            let ok = tokio::time::timeout(Duration::from_secs(5), async {
                let mut line = serde_json::to_vec(&req)?;
                line.push(b'\n');
                pipe.input.write_all(&line).await?;
                pipe.input.flush().await?;
                loop {
                    let raw = read_bounded_line(&mut pipe.reader, MAX_WORKER_LINE_BYTES)
                        .await?
                        .ok_or_else(|| io::Error::other("Model worker exited"))?;
                    let reply: Value = serde_json::from_str(&raw)?;
                    if reply["id"] == req["id"] {
                        return Ok::<(), io::Error>(());
                    }
                }
            })
            .await;
            match ok {
                Ok(Ok(())) => self.reclaimed = true,
                _ => self.stop().await,
            }
        }
    }

    pub async fn run(
        &mut self,
        request: Value,
        cancellation: CancellationToken,
    ) -> Result<Value, EngineError> {
        if cancellation.is_cancelled() {
            return Err(EngineError::Cancelled);
        }
        let pipe = self.ensure_started()?;
        let stderr_log = pipe.stderr_log.clone();
        let response = tokio::select! {
            biased;
            _ = cancellation.cancelled() => Err(EngineError::Cancelled),
            result = tokio::time::timeout(Duration::from_secs(110), async {
                let mut line = serde_json::to_vec(&request).map_err(io::Error::other).map_err(EngineError::Transport)?;
                line.push(b'\n');
                pipe.input.write_all(&line).await.map_err(EngineError::Transport)?;
                pipe.input.flush().await.map_err(EngineError::Transport)?;
                loop {
                    let raw = read_bounded_line(&mut pipe.reader, MAX_WORKER_LINE_BYTES)
                        .await
                        .map_err(EngineError::Transport)?
                        .ok_or_else(|| {
                            let tail = stderr_log.lock().unwrap().back().cloned();
                            let msg = match tail {
                                Some(detail) => format!("Model worker exited: {detail}"),
                                None => "Model worker exited".into(),
                            };
                            EngineError::Transport(io::Error::other(msg))
                        })?;
                    let reply: Value = serde_json::from_str(&raw)
                        .map_err(|e| EngineError::Transport(io::Error::new(io::ErrorKind::InvalidData, e)))?;
                    if reply.get("stage").and_then(Value::as_str).is_some()
                        || reply.get("event").and_then(Value::as_str).is_some()
                    {
                        // Ignore non-terminal streaming partial frames on non-streaming host requests.
                        continue;
                    }
                    if reply["id"] != request["id"] {
                        return Err(EngineError::Transport(io::Error::other("Unexpected worker response")));
                    }
                    if let Some(reason) = reply["error"].as_str().or(reply["translationError"].as_str()) {
                        return Err(EngineError::Rejected(reason.to_owned()));
                    }
                    return Ok(reply);
                }
            }) => result.unwrap_or(Err(EngineError::TimedOut)),
        };
        match &response {
            Ok(_) | Err(EngineError::Rejected(_)) => {
                self.reclaimed = false;
                self.last_used = std::time::Instant::now();
            }
            Err(EngineError::Cancelled | EngineError::TimedOut | EngineError::Transport(_)) => {
                self.stop().await;
                self.last_used = std::time::Instant::now();
            }
        }
        response
    }
}

pub fn wav_pcm(bytes: &[u8]) -> Option<&[u8]> {
    if bytes.get(..4)? != b"RIFF" || bytes.get(8..12)? != b"WAVE" {
        return None;
    }
    let riff_len = u32::from_le_bytes(bytes.get(4..8)?.try_into().ok()?) as usize;
    let riff_end = 8usize.checked_add(riff_len)?;
    if riff_end < 12 || riff_end > bytes.len() {
        return None;
    }
    let mut cursor = 12usize;
    let mut seen_fmt = false;
    let mut format_ok = false;
    let mut pcm = None;
    while cursor + 8 <= riff_end {
        let chunk = bytes.get(cursor..cursor + 4)?;
        let len = u32::from_le_bytes(bytes.get(cursor + 4..cursor + 8)?.try_into().ok()?) as usize;
        let begin = cursor + 8;
        let end = begin.checked_add(len)?;
        if end > riff_end {
            return None;
        }
        let data = bytes.get(begin..end)?;
        match chunk {
            b"fmt " => {
                if seen_fmt {
                    return None;
                }
                seen_fmt = true;
                format_ok = data.len() >= 16
                    && data[0..4] == [1, 0, 1, 0]
                    && data[4..8] == 16000u32.to_le_bytes()
                    && data[8..12] == 32000u32.to_le_bytes()
                    && data[12..14] == [2, 0]
                    && data[14..16] == [16, 0];
            }
            b"data" => {
                if pcm.is_some() {
                    return None;
                }
                pcm = Some(data);
            }
            _ => {}
        }
        cursor = end.checked_add(len % 2)?;
    }
    pcm.filter(|b| format_ok && !b.is_empty() && b.len() <= 960_000 && b.len() % 2 == 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_wav(samples: &[i16]) -> Vec<u8> {
        let pcm_len = (samples.len() * 2) as u32;
        let mut out = Vec::with_capacity(44 + pcm_len as usize);
        out.extend_from_slice(b"RIFF");
        out.extend_from_slice(&(36 + pcm_len).to_le_bytes());
        out.extend_from_slice(b"WAVEfmt ");
        out.extend_from_slice(&16u32.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&16000u32.to_le_bytes());
        out.extend_from_slice(&32000u32.to_le_bytes());
        out.extend_from_slice(&2u16.to_le_bytes());
        out.extend_from_slice(&16u16.to_le_bytes());
        out.extend_from_slice(b"data");
        out.extend_from_slice(&pcm_len.to_le_bytes());
        for s in samples {
            out.extend_from_slice(&s.to_le_bytes());
        }
        out
    }

    #[test]
    fn wav_pcm_accepts_valid_16k_mono_and_rejects_duplicate_or_truncated_chunks() {
        let valid = make_wav(&[-32768, 0, 32767]);
        assert_eq!(wav_pcm(&valid).map(<[u8]>::len), Some(6));

        // Truncated RIFF container
        let mut truncated = valid.clone();
        truncated.pop();
        assert!(wav_pcm(&truncated).is_none());

        // Duplicate data chunk
        let mut dup_data = valid.clone();
        dup_data.extend_from_slice(b"data");
        dup_data.extend_from_slice(&2u32.to_le_bytes());
        dup_data.extend_from_slice(&[0, 0]);
        let new_riff_len = (dup_data.len() - 8) as u32;
        dup_data[4..8].copy_from_slice(&new_riff_len.to_le_bytes());
        assert!(wav_pcm(&dup_data).is_none());
    }
}
