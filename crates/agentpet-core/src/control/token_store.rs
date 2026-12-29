use crate::models::user_home_dir;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use uuid::Uuid;

/// Manages the local bearer token file (`~/.config/agentpet/control.token` on Unix/macOS,
/// `%USERPROFILE%\.config\agentpet\control.token` on Windows) used to authenticate
/// control-plane requests to `LocalControlServer`.
pub struct ControlTokenStore;

impl ControlTokenStore {
    pub fn default_token_path() -> PathBuf {
        user_home_dir()
            .join(".config")
            .join("agentpet")
            .join("control.token")
    }

    /// Generates a cryptographically strong random lowercase hex token (default: 32 bytes = 64 hex chars).
    pub fn generate_token(byte_count: usize) -> String {
        let count = byte_count.max(16);
        let mut bytes = vec![0u8; count];
        getrandom::fill(&mut bytes).expect("OS CSPRNG failure while generating control token");
        const HEX: &[u8; 16] = b"0123456789abcdef";
        let mut out = String::with_capacity(count * 2);
        for b in bytes {
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0f) as usize] as char);
        }
        out
    }

    /// Atomically writes `token` to `path` with strict owner-only permissions
    /// (`0600` on Unix/macOS; owner-only ACL on Windows).
    pub fn write_token(token: &str, path: &Path) -> io::Result<()> {
        let parent = path.parent().unwrap_or_else(|| Path::new("."));
        fs::create_dir_all(parent)?;

        #[cfg(unix)]
        {
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
            let tmp_name = format!(
                ".control.token.{}.{}",
                std::process::id(),
                Uuid::new_v4()
            );
            let tmp_path = parent.join(tmp_name);

            let write_res = (|| -> io::Result<()> {
                let mut file = fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&tmp_path)?;
                file.set_permissions(fs::Permissions::from_mode(0o600))?;
                file.write_all(format!("{token}\n").as_bytes())?;
                file.sync_all()?;
                Ok(())
            })();

            if let Err(err) = write_res {
                let _ = fs::remove_file(&tmp_path);
                return Err(err);
            }

            if let Err(err) = fs::rename(&tmp_path, path) {
                let _ = fs::remove_file(&tmp_path);
                return Err(err);
            }
            fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
            Ok(())
        }

        #[cfg(target_os = "windows")]
        {
            let tmp_name = format!(
                ".control.token.{}.{}",
                std::process::id(),
                Uuid::new_v4()
            );
            let tmp_path = parent.join(tmp_name);
            let write_res = (|| -> io::Result<()> {
                let mut file = fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&tmp_path)?;
                file.write_all(format!("{token}\n").as_bytes())?;
                file.sync_all()?;
                Ok(())
            })();
            if let Err(err) = write_res {
                let _ = fs::remove_file(&tmp_path);
                return Err(err);
            }
            // On Windows `fs::rename` fails if destination exists; remove prior file before rename.
            let _ = fs::remove_file(path);
            if let Err(err) = fs::rename(&tmp_path, path) {
                let _ = fs::remove_file(&tmp_path);
                return Err(err);
            }
            // Restrict ACL to the current user only (best-effort; %USERPROFILE% is already user-scoped).
            if let Ok(user) = std::env::var("USERNAME") {
                if !user.trim().is_empty() {
                    use std::os::windows::process::CommandExt;
                    use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;
                    let grant = format!("{}:(R,W)", user.trim());
                    let _ = std::process::Command::new("icacls")
                        .arg(path)
                        .args(["/inheritance:r", "/grant:r", &grant])
                        .creation_flags(CREATE_NO_WINDOW)
                        .output();
                }
            }
            Ok(())
        }
    }

    /// Reads and trims the bearer token from `path`, returning `None` if absent or empty.
    pub fn read_token(path: &Path) -> Option<String> {
        let raw = fs::read_to_string(path).ok()?;
        let trimmed = raw.trim();
        (!trimmed.is_empty()).then(|| trimmed.to_string())
    }

    /// Removes the token file at `path`. If `expected_token` is provided, only deletes when
    /// the current file contents still match `expected_token`.
    pub fn remove_token(path: &Path, expected_token: Option<&str>) {
        if let Some(expected) = expected_token {
            match Self::read_token(path) {
                Some(ref current) if current == expected => {}
                _ => return,
            }
        }
        let _ = fs::remove_file(path);
    }

    /// Constant-time comparison for Bearer token verification.
    pub fn constant_time_eq(a: &str, b: &str) -> bool {
        let ab = a.as_bytes();
        let bb = b.as_bytes();
        if ab.len() != bb.len() {
            return false;
        }
        let mut diff: u8 = 0;
        for (&x, &y) in ab.iter().zip(bb.iter()) {
            diff |= x ^ y;
        }
        diff == 0
    }
}
