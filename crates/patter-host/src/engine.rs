use serde_json::Value;
use std::{
    io,
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    process::{Child, ChildStdin, ChildStdout, Command},
};
use tokio_util::sync::CancellationToken;

pub struct Engine {
    executable: PathBuf,
    asr: PathBuf,
    mt: PathBuf,
    diarizer: Option<PathBuf>,
    vad: Option<PathBuf>,
    process: Option<Pipe>,
    pub last_used: std::time::Instant,
}
struct Pipe {
    child: Child,
    input: ChildStdin,
    lines: Lines<BufReader<ChildStdout>>,
}

impl Engine {
    pub fn new(
        worker: &Path,
        asr: &Path,
        mt: &Path,
        diarizer: Option<PathBuf>,
        vad: Option<PathBuf>,
    ) -> Self {
        Self {
            executable: worker.into(),
            asr: asr.into(),
            mt: mt.into(),
            diarizer,
            vad,
            process: None,
            last_used: std::time::Instant::now(),
        }
    }
    pub async fn stop(&mut self) {
        if let Some(mut pipe) = self.process.take() {
            let _ = pipe.child.kill().await;
        }
    }
    pub async fn run(
        &mut self,
        request: Value,
        cancellation: CancellationToken,
    ) -> io::Result<Value> {
        if self.process.is_none() {
            let mut command = Command::new(&self.executable);
            if let Some(diarizer) = &self.diarizer {
                command.arg("--diarization").arg(diarizer);
            }
            if let Some(vad) = &self.vad {
                command.arg("--vad").arg(vad);
            }
            let mut child = command
                .arg("--asr")
                .arg(&self.asr)
                .arg("--mt")
                .arg(&self.mt)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .kill_on_drop(true)
                .spawn()?;
            self.process = Some(Pipe {
                input: child.stdin.take().unwrap(),
                lines: BufReader::new(child.stdout.take().unwrap()).lines(),
                child,
            });
        }
        let pipe = self.process.as_mut().unwrap();
        let response = tokio::select! {
            _ = cancellation.cancelled() => Err(io::Error::new(io::ErrorKind::Interrupted, "Request cancelled")),
            result = tokio::time::timeout(Duration::from_secs(110), async {
                let mut line = serde_json::to_vec(&request)?;
                line.push(b'\n');
                pipe.input.write_all(&line).await?;
                pipe.input.flush().await?;
                let raw = pipe.lines.next_line().await?.ok_or_else(|| io::Error::other("Model worker exited"))?;
                let reply: Value = serde_json::from_str(&raw)?;
                if reply["id"] != request["id"] { return Err(io::Error::other("Unexpected worker response")); }
                if let Some(reason) = reply["error"].as_str().or(reply["translationError"].as_str()) { return Err(io::Error::other(reason.to_owned())); }
                Ok(reply)
            }) => result.unwrap_or_else(|_| Err(io::Error::new(io::ErrorKind::TimedOut,"Model timed out"))),
        };
        if response.is_err() {
            self.stop().await;
        }
        self.last_used = std::time::Instant::now();
        response
    }
}

pub fn wav_pcm(bytes: &[u8]) -> Option<&[u8]> {
    if bytes.get(..4)? != b"RIFF" || bytes.get(8..12)? != b"WAVE" {
        return None;
    }
    let mut cursor = 12usize;
    let mut format_ok = false;
    let mut pcm = None;
    while cursor + 8 <= bytes.len() {
        let chunk = bytes.get(cursor..cursor + 4)?;
        let len = u32::from_le_bytes(bytes.get(cursor + 4..cursor + 8)?.try_into().ok()?) as usize;
        let begin = cursor + 8;
        let data = bytes.get(begin..begin.checked_add(len)?)?;
        match chunk {
            b"fmt " => {
                format_ok = data.len() >= 16
                    && data[0..4] == [1, 0, 1, 0]
                    && data[4..8] == 16000u32.to_le_bytes()
                    && data[14..16] == [16, 0]
            }
            b"data" => pcm = Some(data),
            _ => {}
        }
        cursor = begin + len + (len % 2);
    }
    pcm.filter(|b| format_ok && !b.is_empty() && b.len() <= 960_000 && b.len() % 2 == 0)
}
