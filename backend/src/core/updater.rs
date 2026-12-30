use std::fs;
use std::io::Cursor;
use std::path::Path;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use flate2::read::GzDecoder;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tar::Archive;
use tokio::process::Command;
use tracing::{info, warn};

use crate::config::AppConfig;
use crate::core::CoreManager;

const UPSTREAM_REPO: &str = "concord-net/concord";
static UPGRADE_IN_PROGRESS: AtomicBool = AtomicBool::new(false);

#[derive(Debug, Clone, Serialize)]
pub struct CoreUpdateInfo {
    #[serde(rename = "currentVersion")]
    pub current_version: String,
    #[serde(rename = "latestVersion")]
    pub latest_version: String,
    #[serde(rename = "updateAvailable")]
    pub update_available: bool,
    #[serde(rename = "publishedAt")]
    pub published_at: String,
    #[serde(rename = "releaseUrl")]
    pub release_url: String,
    #[serde(rename = "releaseNotes")]
    pub release_notes: String,
    #[serde(rename = "assetName")]
    pub asset_name: String,
    #[serde(rename = "assetSize")]
    pub asset_size: u64,
    #[serde(rename = "corePath")]
    pub core_path: String,
    pub persisted: bool,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct CoreUpgradeRequest {
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub proxy: String,
    #[serde(default)]
    pub mirror: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct CoreUpgradeResult {
    pub ok: bool,
    #[serde(rename = "previousVersion")]
    pub previous_version: String,
    #[serde(rename = "newVersion")]
    pub new_version: String,
    #[serde(rename = "assetName")]
    pub asset_name: String,
    pub sha256: String,
    #[serde(rename = "corePath")]
    pub core_path: String,
}

#[derive(Debug, Deserialize)]
struct GhRelease {
    tag_name: String,
    #[serde(default)]
    html_url: String,
    #[serde(default)]
    published_at: String,
    #[serde(default)]
    body: String,
    #[serde(default)]
    assets: Vec<GhAsset>,
}

#[derive(Debug, Deserialize)]
struct GhAsset {
    name: String,
    browser_download_url: String,
    #[serde(default)]
    size: u64,
}

/// Seed `<data_dir>/bin/concord` (and `libconcord_tsnet.so` + `concord-version`) from the image's
/// bundled seed directory on first boot. Existing runnable persisted binaries are never overwritten,
/// so in-panel core upgrades survive Docker container recreations and panel upgrades. If an existing
/// persisted binary is incompatible with the current runtime (e.g. legacy glibc binary after
/// upgrading to the musl runtime), it is automatically re-seeded from the bundled musl binary.
pub fn ensure_persisted_core(cfg: &AppConfig) {
    if cfg.concord_bin_override.is_some() {
        return;
    }
    if let Err(e) = fs::create_dir_all(&cfg.bin_dir) {
        warn!("failed to create persisted bin dir {}: {e}", cfg.bin_dir.display());
        return;
    }
    let dst_bin = cfg.persisted_core_path();
    let dst_tsnet = cfg.persisted_tsnet_path();
    let dst_ver = cfg.persisted_version_path();

    let seed_candidates: Vec<PathBufPair> = match &cfg.seed_dir {
        Some(dir) => vec![PathBufPair {
            bin: dir.join("concord"),
            tsnet: dir.join("libconcord_tsnet.so"),
            ver: dir.join("concord-version"),
        }],
        None => vec![PathBufPair {
            bin: "/usr/local/bin/concord".into(),
            tsnet: "/usr/local/bin/libconcord_tsnet.so".into(),
            ver: "/etc/concord-version".into(),
        }],
    };

    if dst_bin.is_file() {
        if probe_binary_runnable(cfg, &dst_bin) {
            return;
        }
        // Only overwrite an unrunnable persisted core if we have a working seed replacement
        // (avoids clobbering user binaries on unexpected transient errors or non-Linux tests).
        let has_working_seed = seed_candidates
            .iter()
            .any(|src| src.bin.is_file() && probe_binary_runnable(cfg, &src.bin));
        if !has_working_seed {
            return;
        }
        warn!(
            "Existing persisted core at {} is not runnable in this runtime (e.g. glibc -> musl migration); re-seeding from bundled core",
            dst_bin.display()
        );
    }

    for src in seed_candidates {
        if !src.bin.is_file() {
            continue;
        }
        match fs::copy(&src.bin, &dst_bin) {
            Ok(_) => {
                set_executable(&dst_bin);
                if src.tsnet.is_file() && fs::copy(&src.tsnet, &dst_tsnet).is_ok() {
                    set_executable(&dst_tsnet);
                }
                if src.ver.is_file() {
                    let _ = fs::copy(&src.ver, &dst_ver);
                }
                info!("Seeded persisted Concord core into {}", dst_bin.display());
                return;
            }
            Err(e) => warn!("failed to seed Concord core from {}: {e}", src.bin.display()),
        }
    }
}

struct PathBufPair {
    bin: std::path::PathBuf,
    tsnet: std::path::PathBuf,
    ver: std::path::PathBuf,
}

#[cfg(target_os = "linux")]
fn musl_loader_path(cfg: &AppConfig) -> Option<std::path::PathBuf> {
    if cfg.concord_bin_override.is_some() {
        return None;
    }
    let musl_dir = cfg.musl_dir.as_ref()?;
    let ld_name = if cfg!(target_arch = "aarch64") {
        "ld-musl-aarch64.so.1"
    } else {
        "ld-musl-x86_64.so.1"
    };
    let ld_path = musl_dir.join(ld_name);
    ld_path.is_file().then_some(ld_path)
}

#[cfg(target_os = "linux")]
fn compose_library_path(cfg: &AppConfig, binary_path: &Path) -> String {
    let mut parts: Vec<String> = Vec::new();
    if let Some(parent) = binary_path.parent() {
        let s = parent.to_string_lossy().to_string();
        if !s.is_empty() {
            parts.push(s);
        }
    }
    if let Some(musl_dir) = &cfg.musl_dir {
        let s = musl_dir.to_string_lossy().to_string();
        if !s.is_empty() && !parts.contains(&s) {
            parts.push(s);
        }
    }
    if let Ok(existing) = std::env::var("LD_LIBRARY_PATH") {
        for seg in existing.split(':').filter(|s| !s.is_empty()) {
            let s = seg.to_string();
            if !parts.contains(&s) {
                parts.push(s);
            }
        }
    }
    parts.join(":")
}

fn apply_low_rss_env(cmd: &mut Command) {
    if std::env::var("_RJEM_MALLOC_CONF").is_err() {
        cmd.env(
            "_RJEM_MALLOC_CONF",
            "narenas:1,dirty_decay_ms:0,muzzy_decay_ms:0,tcache:false",
        );
    }
}

/// Build a tokio `Command` for `binary_path`.
/// On Linux, when a self-contained musl runtime (`CONCORD_MUSL_DIR`) is present, launches
/// `concord` via the bundled `ld-musl-*.so.1` loader so the musl + jemalloc low-RSS core
/// runs universally across any glibc or musl Linux distro and router without host library deps.
/// Also configures `--library-path` / `LD_LIBRARY_PATH` so `libconcord_tsnet.so` beside
/// `<data_dir>/bin/concord` loads automatically.
#[allow(unused_variables)]
pub fn build_concord_command(cfg: &AppConfig, binary_path: &Path) -> Command {
    #[cfg(target_os = "linux")]
    {
        let lib_path = compose_library_path(cfg, binary_path);
        if let Some(ld_path) = musl_loader_path(cfg) {
            let mut cmd = Command::new(&ld_path);
            if !lib_path.is_empty() {
                cmd.arg("--library-path").arg(&lib_path);
                cmd.env("LD_LIBRARY_PATH", &lib_path);
            }
            cmd.arg(binary_path);
            apply_low_rss_env(&mut cmd);
            return cmd;
        }
        let mut cmd = Command::new(binary_path);
        if !lib_path.is_empty() {
            cmd.env("LD_LIBRARY_PATH", &lib_path);
        }
        apply_low_rss_env(&mut cmd);
        return cmd;
    }

    #[cfg(not(target_os = "linux"))]
    {
        let mut cmd = Command::new(binary_path);
        apply_low_rss_env(&mut cmd);
        cmd
    }
}

/// Quick synchronous probe to verify a Concord binary is runnable in the current runtime.
#[allow(unused_variables)]
pub fn probe_binary_runnable(cfg: &AppConfig, binary_path: &Path) -> bool {
    #[cfg(target_os = "linux")]
    let mut cmd = {
        let lib_path = compose_library_path(cfg, binary_path);
        if let Some(ld_path) = musl_loader_path(cfg) {
            let mut c = std::process::Command::new(&ld_path);
            if !lib_path.is_empty() {
                c.arg("--library-path").arg(&lib_path);
                c.env("LD_LIBRARY_PATH", &lib_path);
            }
            c.arg(binary_path);
            c
        } else {
            let mut c = std::process::Command::new(binary_path);
            if !lib_path.is_empty() {
                c.env("LD_LIBRARY_PATH", &lib_path);
            }
            c
        }
    };
    #[cfg(not(target_os = "linux"))]
    let mut cmd = std::process::Command::new(binary_path);

    cmd.arg("--version")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

pub async fn check_upstream_update(
    cfg: &AppConfig,
    current_version: &str,
    proxy: &str,
    mirror: &str,
) -> Result<CoreUpdateInfo, String> {
    let client = build_http_client(proxy, Duration::from_secs(20))?;
    let rel = fetch_release(&client, "latest").await?;
    let suffix = target_asset_suffix()?;
    let asset = rel
        .assets
        .iter()
        .find(|a| a.name.ends_with(suffix))
        .ok_or_else(|| format!("no release asset matching *{suffix} in {}", rel.tag_name))?;

    let _ = mirror;
    let active_bin = cfg.active_core_binary();
    let persisted = cfg.concord_bin_override.is_none() && cfg.persisted_core_path().is_file();

    Ok(CoreUpdateInfo {
        current_version: current_version.to_string(),
        latest_version: rel.tag_name.clone(),
        update_available: !versions_match(current_version, &rel.tag_name),
        published_at: rel.published_at,
        release_url: rel.html_url,
        release_notes: rel.body.chars().take(4000).collect(),
        asset_name: asset.name.clone(),
        asset_size: asset.size,
        core_path: active_bin.to_string_lossy().to_string(),
        persisted,
    })
}

pub async fn upgrade_core(
    core: &Arc<CoreManager>,
    cfg: &AppConfig,
    req: CoreUpgradeRequest,
) -> Result<CoreUpgradeResult, String> {
    if cfg.concord_bin_override.is_some() {
        return Err(
            "CONCORD_BIN override is set; unset CONCORD_BIN to use the persisted upgradable core in <data_dir>/bin."
                .into(),
        );
    }
    if UPGRADE_IN_PROGRESS
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return Err("another Concord core upgrade is already in progress".into());
    }
    struct Guard;
    impl Drop for Guard {
        fn drop(&mut self) {
            UPGRADE_IN_PROGRESS.store(false, Ordering::SeqCst);
        }
    }
    let _guard = Guard;

    let previous_version = core.status().concord_version;
    let client = build_http_client(&req.proxy, Duration::from_secs(180))?;
    let requested_tag = if req.version.trim().is_empty() {
        "latest"
    } else {
        req.version.trim()
    };
    let rel = fetch_release(&client, requested_tag).await?;
    let suffix = target_asset_suffix()?;

    let asset = rel
        .assets
        .iter()
        .find(|a| a.name.ends_with(suffix))
        .ok_or_else(|| format!("no asset matching *{suffix} in release {}", rel.tag_name))?;
    let sums_asset = rel
        .assets
        .iter()
        .find(|a| a.name == "SHA256SUMS")
        .ok_or_else(|| format!("SHA256SUMS missing in release {}", rel.tag_name))?;

    let asset_url = apply_mirror(&asset.browser_download_url, &req.mirror);
    let sums_url = apply_mirror(&sums_asset.browser_download_url, &req.mirror);

    info!("Downloading Concord core {} ({})...", rel.tag_name, asset.name);
    let archive_bytes = download_bytes(&client, &asset_url).await?;
    let sums_text = String::from_utf8(download_bytes(&client, &sums_url).await?)
        .map_err(|e| format!("invalid UTF-8 in SHA256SUMS: {e}"))?;

    let expected_hash = find_expected_sha256(&sums_text, &asset.name)
        .ok_or_else(|| format!("SHA256SUMS does not list {}", asset.name))?;
    let actual_hash = hex::encode(Sha256::digest(&archive_bytes));
    if !actual_hash.eq_ignore_ascii_case(&expected_hash) {
        return Err(format!(
            "SHA256 verification failed for {} (expected {}, got {})",
            asset.name, expected_hash, actual_hash
        ));
    }
    info!("SHA256 verified for {} ({actual_hash})", asset.name);

    fs::create_dir_all(&cfg.bin_dir).map_err(|e| format!("create bin dir: {e}"))?;
    let staging_dir = cfg.bin_dir.join(".staging");
    let _ = fs::remove_dir_all(&staging_dir);
    fs::create_dir_all(&staging_dir).map_err(|e| format!("create staging dir: {e}"))?;
    let staged_bin = staging_dir.join(if cfg!(windows) { "concord.exe" } else { "concord" });
    let staged_tsnet = staging_dir.join("libconcord_tsnet.so");

    let has_tsnet = extract_concord_assets(&archive_bytes, &staged_bin, &staged_tsnet)?;
    set_executable(&staged_bin);
    if has_tsnet {
        set_executable(&staged_tsnet);
    }

    // Preflight test new binary against current synthesized config BEFORE stopping active core
    let merged = core.synthesize_current()?;
    let preflight_cfg = staging_dir.join("preflight.yaml");
    fs::write(&preflight_cfg, &merged).map_err(|e| format!("write preflight config: {e}"))?;

    let check_out = tokio::time::timeout(
        Duration::from_secs(20),
        build_concord_command(cfg, &staged_bin)
            .arg("-t")
            .arg("-c")
            .arg(&preflight_cfg)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output(),
    )
    .await
    .map_err(|_| "new Concord binary preflight (-t) timed out".to_string())?
    .map_err(|e| format!("failed to execute new Concord binary: {e}"))?;

    if !check_out.status.success() {
        let msg = format!(
            "{} {}",
            String::from_utf8_lossy(&check_out.stdout).trim(),
            String::from_utf8_lossy(&check_out.stderr).trim()
        );
        let _ = fs::remove_dir_all(&staging_dir);
        return Err(format!(
            "new Concord {} rejected current config during preflight (-t); upgrade aborted with zero downtime: {}",
            rel.tag_name,
            msg.trim()
        ));
    }

    let dst_bin = cfg.persisted_core_path();
    let dst_tsnet = cfg.persisted_tsnet_path();
    let backup_bin = cfg.bin_dir.join("concord.bak");
    let backup_tsnet = cfg.bin_dir.join("libconcord_tsnet.so.bak");
    let ver_file = cfg.persisted_version_path();
    let old_ver_content = fs::read_to_string(&ver_file).ok();

    let _ = core.stop().await;

    let had_bin = dst_bin.is_file();
    let had_tsnet = dst_tsnet.is_file();
    if had_bin {
        let _ = fs::remove_file(&backup_bin);
        fs::rename(&dst_bin, &backup_bin).map_err(|e| format!("backup existing concord: {e}"))?;
    }
    if had_tsnet && has_tsnet {
        let _ = fs::remove_file(&backup_tsnet);
        let _ = fs::rename(&dst_tsnet, &backup_tsnet);
    }

    if let Err(e) = fs::rename(&staged_bin, &dst_bin) {
        if had_bin {
            let _ = fs::rename(&backup_bin, &dst_bin);
        }
        if had_tsnet && backup_tsnet.is_file() {
            let _ = fs::rename(&backup_tsnet, &dst_tsnet);
        }
        let _ = fs::remove_dir_all(&staging_dir);
        let _ = core.start().await;
        return Err(format!("install new concord binary: {e}"));
    }
    if has_tsnet {
        let _ = fs::rename(&staged_tsnet, &dst_tsnet);
    }

    let _ = fs::write(&ver_file, format!("{}\n", rel.tag_name));
    let _ = fs::remove_dir_all(&staging_dir);

    core.set_concord_version(&rel.tag_name);
    let (_, start_res) = core.start().await;
    if let Err(start_err) = start_res {
        warn!("New Concord {} failed to start ({start_err}); rolling back!", rel.tag_name);
        let _ = core.stop().await;
        if had_bin && backup_bin.is_file() {
            let _ = fs::remove_file(&dst_bin);
            let _ = fs::rename(&backup_bin, &dst_bin);
        }
        if had_tsnet && backup_tsnet.is_file() {
            let _ = fs::remove_file(&dst_tsnet);
            let _ = fs::rename(&backup_tsnet, &dst_tsnet);
        }
        if let Some(old_v) = old_ver_content {
            let _ = fs::write(&ver_file, old_v);
        }
        core.set_concord_version(&previous_version);
        let _ = core.start().await;
        return Err(format!(
            "new Concord {} failed to start ({start_err}); rolled back to {}",
            rel.tag_name, previous_version
        ));
    }

    let _ = fs::remove_file(&backup_bin);
    let _ = fs::remove_file(&backup_tsnet);
    let final_ver = core.status().concord_version;
    info!(
        "Upgraded Concord core in {} from {} to {}",
        dst_bin.display(),
        previous_version,
        final_ver
    );

    Ok(CoreUpgradeResult {
        ok: true,
        previous_version,
        new_version: final_ver,
        asset_name: asset.name.clone(),
        sha256: actual_hash,
        core_path: dst_bin.to_string_lossy().to_string(),
    })
}

fn target_asset_suffix() -> Result<&'static str, String> {
    match (std::env::consts::OS, std::env::consts::ARCH) {
        ("linux", "x86_64") => Ok("-x86_64-unknown-linux-musl.tar.gz"),
        ("linux", "aarch64") => Ok("-aarch64-unknown-linux-musl.tar.gz"),
        (os, arch) => Err(format!(
            "in-panel core upgrade is only supported on Linux amd64/arm64 (current: {os}/{arch})"
        )),
    }
}

fn build_http_client(proxy: &str, timeout: Duration) -> Result<reqwest::Client, String> {
    let mut b = reqwest::Client::builder()
        .timeout(timeout)
        .user_agent("concord-client");
    if !proxy.trim().is_empty() {
        let p = reqwest::Proxy::all(proxy.trim()).map_err(|e| format!("invalid proxy URL: {e}"))?;
        b = b.proxy(p);
    }
    b.build().map_err(|e| format!("build http client: {e}"))
}

async fn fetch_release(client: &reqwest::Client, tag: &str) -> Result<GhRelease, String> {
    let url = if tag == "latest" {
        format!("https://api.github.com/repos/{UPSTREAM_REPO}/releases/latest")
    } else {
        let encoded = tag.replace('+', "%2B");
        format!("https://api.github.com/repos/{UPSTREAM_REPO}/releases/tags/{encoded}")
    };
    let resp = client
        .get(&url)
        .header("Accept", "application/vnd.github+json")
        .send()
        .await
        .map_err(|e| format!("query GitHub release ({url}): {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("GitHub API returned {} for {url}", resp.status()));
    }
    let bytes = resp
        .bytes()
        .await
        .map_err(|e| format!("read GitHub release body: {e}"))?;
    serde_json::from_slice::<GhRelease>(&bytes)
        .map_err(|e| format!("parse GitHub release JSON: {e}"))
}

async fn download_bytes(client: &reqwest::Client, url: &str) -> Result<Vec<u8>, String> {
    let resp = client
        .get(url)
        .send()
        .await
        .map_err(|e| format!("download {url}: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("download failed ({}) for {url}", resp.status()));
    }
    resp.bytes()
        .await
        .map(|b| b.to_vec())
        .map_err(|e| format!("read body from {url}: {e}"))
}

fn apply_mirror(url: &str, mirror: &str) -> String {
    let m = mirror.trim().trim_end_matches('/');
    if m.is_empty() {
        url.to_string()
    } else {
        format!("{m}/{url}")
    }
}

pub fn find_expected_sha256(sums_text: &str, asset_name: &str) -> Option<String> {
    for line in sums_text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let hash = parts.next()?;
        let file = parts.next()?.trim_start_matches('*').trim_start_matches("./");
        if file == asset_name || file.ends_with(&format!("/{asset_name}")) {
            return Some(hash.to_string());
        }
    }
    None
}

fn extract_concord_assets(
    bytes: &[u8],
    dst_bin: &Path,
    dst_tsnet: &Path,
) -> Result<bool, String> {
    let gz = GzDecoder::new(Cursor::new(bytes));
    let mut archive = Archive::new(gz);
    let mut found_bin = false;
    let mut found_tsnet = false;

    for entry in archive.entries().map_err(|e| format!("read tar: {e}"))? {
        let mut entry = entry.map_err(|e| format!("tar entry: {e}"))?;
        let path = entry.path().map_err(|e| format!("tar path: {e}"))?;
        let fname = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or_default();
        if fname == "concord" {
            let mut out =
                fs::File::create(dst_bin).map_err(|e| format!("create staged concord: {e}"))?;
            std::io::copy(&mut entry, &mut out)
                .map_err(|e| format!("extract concord binary: {e}"))?;
            found_bin = true;
        } else if fname == "libconcord_tsnet.so" {
            let mut out =
                fs::File::create(dst_tsnet).map_err(|e| format!("create staged tsnet: {e}"))?;
            std::io::copy(&mut entry, &mut out)
                .map_err(|e| format!("extract libconcord_tsnet.so: {e}"))?;
            found_tsnet = true;
        }
    }
    if !found_bin {
        return Err("release tarball does not contain a 'concord' executable".into());
    }
    Ok(found_tsnet)
}

pub fn versions_match(current: &str, latest_tag: &str) -> bool {
    let norm = |s: &str| {
        s.trim()
            .strip_prefix("concord")
            .unwrap_or(s.trim())
            .trim()
            .trim_start_matches('v')
            .to_ascii_lowercase()
    };
    let a = norm(current);
    let b = norm(latest_tag);
    if a.is_empty() || a == "unknown" || b.is_empty() {
        return false;
    }
    a == b || a.contains(&b)
}

fn set_executable(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o755));
    }
    let _ = path;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_sha256_and_version_matching() {
        let sums = "abcdef0123  concord-v0.1.1.3-x86_64-unknown-linux-musl.tar.gz\n";
        assert_eq!(
            find_expected_sha256(sums, "concord-v0.1.1.3-x86_64-unknown-linux-musl.tar.gz"),
            Some("abcdef0123".to_string())
        );
        assert!(versions_match("v0.1.1+3", "v0.1.1+3"));
        assert!(!versions_match("v0.1.0+3", "v0.1.1+3"));
    }
}
