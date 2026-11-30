// Browser sessions use an opaque cookie. Only its digest and verified profile are persisted.
use std::{
    collections::HashMap,
    fs::{self, File, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};

use crate::game::{ACCOUNT_SECONDS, Profile, random_token};

#[derive(Deserialize, Serialize)]
struct Account {
    profile: Profile,
    expires: u64,
}

#[derive(Default)]
pub struct Accounts {
    dir: Option<PathBuf>,
    records: HashMap<String, Account>,
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub fn cookie_key(token: &str) -> String {
    digest(&SHA256, token.as_bytes())
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

fn sync_dir(dir: &Path) -> io::Result<()> {
    #[cfg(unix)]
    File::open(dir)?.sync_all()?;
    Ok(())
}

impl Accounts {
    pub fn open(dir: PathBuf) -> io::Result<Self> {
        fs::create_dir_all(&dir)?;
        let mut records = HashMap::new();
        for entry in fs::read_dir(&dir)? {
            let entry = entry?;
            let name = entry.file_name();
            let Some(key) = name
                .to_str()
                .filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
            else {
                continue;
            };
            let record: Account = serde_json::from_reader(File::open(entry.path())?)?;
            if record.expires > now() {
                records.insert(key.to_owned(), record);
            } else {
                fs::remove_file(entry.path())?;
            }
        }
        Ok(Self {
            dir: Some(dir),
            records,
        })
    }

    pub fn profile(&self, key: &str) -> Option<&Profile> {
        self.records
            .get(key)
            .filter(|a| a.expires > now())
            .map(|a| &a.profile)
    }

    pub fn active_profiles(&self) -> impl Iterator<Item = (&Profile, u64)> {
        let time = now();
        self.records
            .values()
            .filter(move |a| a.expires > time)
            .map(|a| (&a.profile, a.expires.saturating_sub(ACCOUNT_SECONDS) * 1000))
    }

    pub fn issue(&mut self, profile: Profile) -> io::Result<String> {
        let token = random_token(32);
        let key = cookie_key(&token);
        let record = Account {
            profile,
            expires: now() + ACCOUNT_SECONDS,
        };
        if let Some(dir) = &self.dir {
            let temp = dir.join(format!("{key}.tmp"));
            let mut options = OpenOptions::new();
            options.create_new(true).write(true);
            #[cfg(unix)]
            std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
            let mut file = options.open(&temp)?;
            serde_json::to_writer(&mut file, &record)?;
            file.flush()?;
            file.sync_all()?;
            drop(file);
            fs::rename(temp, dir.join(&key))?;
            sync_dir(dir)?;
        }
        self.records.insert(key, record);
        Ok(token)
    }

    pub fn remove(&mut self, key: &str) -> io::Result<bool> {
        if !self.records.contains_key(key) {
            return Ok(false);
        }
        if let Some(dir) = &self.dir {
            match fs::remove_file(dir.join(key)) {
                Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
                _ => sync_dir(dir)?,
            }
        }
        Ok(self.records.remove(key).is_some())
    }

    pub fn expired(&self) -> Vec<String> {
        let time = now();
        self.records
            .iter()
            .filter(|(_, a)| a.expires <= time)
            .map(|(k, _)| k.clone())
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn restarts_restore_only_unexpired_sessions_and_logout_is_durable() {
        let dir = std::env::temp_dir().join(format!("wzq-login-test-{}", random_token(16)));
        let mut accounts = Accounts::open(dir.clone()).unwrap();
        let profile = Profile {
            id: 42,
            username: "棋友".into(),
            avatar: String::new(),
            admin: false,
        };
        let cookie = accounts.issue(profile.clone()).unwrap();
        let key = cookie_key(&cookie);
        let file = fs::read_to_string(dir.join(&key)).unwrap();
        assert!(!file.contains(&cookie));
        let expired = cookie_key("expired");
        fs::write(
            dir.join(&expired),
            serde_json::to_vec(&Account {
                profile,
                expires: 0,
            })
            .unwrap(),
        )
        .unwrap();
        let mut restarted = Accounts::open(dir.clone()).unwrap();
        assert_eq!(restarted.profile(&key).unwrap().id, 42);
        assert!(restarted.profile(&expired).is_none());
        assert!(!dir.join(expired).exists());
        assert!(restarted.remove(&key).unwrap());
        assert!(Accounts::open(dir.clone()).unwrap().profile(&key).is_none());
        fs::remove_dir_all(dir).unwrap();
    }
}
