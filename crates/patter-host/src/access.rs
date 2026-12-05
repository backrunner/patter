use rand::{rngs::OsRng, RngCore};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs::{self, OpenOptions},
    io::{self, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};
use subtle::ConstantTimeEq;

pub fn secret() -> String {
    let mut bytes = [0; 32];
    OsRng.fill_bytes(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
pub fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub audio: bool,
    pub text: bool,
}

#[derive(Serialize, Deserialize)]
struct Identity {
    cert: Vec<u8>,
    key: Vec<u8>,
    devices: HashMap<String, Device>,
}

pub struct Access {
    path: PathBuf,
    identity: Identity,
    invite: Option<(String, Instant, bool, bool)>,
}

impl Access {
    pub fn open(dir: &Path) -> io::Result<Self> {
        fs::create_dir_all(dir)?;
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
        let path = dir.join("identity.json");
        let identity = match fs::read(&path) {
            Ok(data) => serde_json::from_slice(&data)?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                let pair = rcgen::generate_simple_self_signed(vec!["patter.local".to_string()])
                    .map_err(io::Error::other)?;
                Identity {
                    cert: pair.cert.der().to_vec(),
                    key: pair.signing_key.serialize_der(),
                    devices: HashMap::new(),
                }
            }
            Err(e) => return Err(e),
        };
        let access = Self {
            path,
            identity,
            invite: None,
        };
        access.save()?;
        Ok(access)
    }
    pub fn tls(&self) -> io::Result<tokio_rustls::rustls::ServerConfig> {
        use tokio_rustls::rustls::{pki_types::PrivatePkcs8KeyDer, ServerConfig};
        ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(
                vec![self.identity.cert.clone().into()],
                PrivatePkcs8KeyDer::from(self.identity.key.clone()).into(),
            )
            .map_err(io::Error::other)
    }
    pub fn fingerprint(&self) -> String {
        digest(&self.identity.cert)
    }
    pub fn devices(&self) -> Vec<&Device> {
        self.identity.devices.values().collect()
    }
    pub fn invite(&mut self, audio: bool, text: bool) -> String {
        let code = secret();
        self.invite = Some((code.clone(), Instant::now(), audio, text));
        code
    }
    pub fn pair(&mut self, code: &str, name: &str) -> io::Result<Option<String>> {
        let Some((expected, created, audio, text)) = &self.invite else {
            return Ok(None);
        };
        if created.elapsed() > Duration::from_secs(300)
            || !bool::from(expected.as_bytes().ct_eq(code.as_bytes()))
        {
            return Ok(None);
        }
        let token = secret();
        let hashed = digest(token.as_bytes());
        self.identity.devices.insert(
            hashed.clone(),
            Device {
                id: secret()[..16].into(),
                name: name.chars().filter(|c| !c.is_control()).take(80).collect(),
                audio: *audio,
                text: *text,
            },
        );
        if let Err(e) = self.save() {
            self.identity.devices.remove(&hashed);
            return Err(e);
        }
        self.invite = None;
        Ok(Some(token))
    }
    pub fn authorize(&self, token: &str) -> Option<Device> {
        self.identity
            .devices
            .get(&digest(token.as_bytes()))
            .cloned()
    }
    pub fn revoke(&mut self, id: &str) -> io::Result<()> {
        let previous = self.identity.devices.clone();
        self.identity.devices.retain(|_, d| d.id != id);
        if let Err(e) = self.save() {
            self.identity.devices = previous;
            return Err(e);
        }
        Ok(())
    }
    fn save(&self) -> io::Result<()> {
        let temp = self.path.with_extension(secret());
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&temp)?;
        let result = (|| {
            file.write_all(&serde_json::to_vec(&self.identity)?)?;
            file.sync_all()?;
            fs::rename(&temp, &self.path)
        })();
        if result.is_err() {
            let _ = fs::remove_file(temp);
        }
        result
    }
}
