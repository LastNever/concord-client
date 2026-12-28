import React, { useRef, useState } from 'react';
import {
  ArrowUpCircle,
  CheckCircle2,
  Download,
  ExternalLink,
  KeyRound,
  Languages,
  Palette,
  RefreshCw,
  Server,
  Upload,
} from 'lucide-react';
import { api } from '../lib/api';
import type { CoreUpdateInfo } from '../types/api';
import { useI18n } from '../context/I18nContext';
import { useTheme, type ThemeMode } from '../context/ThemeContext';
import { useLive } from '../context/LiveContext';
import { useToast } from '../context/ToastContext';
import { Button, Card, Input, SegmentedControl } from '../components/ui';

export function SettingsPage({
  authEnabled,
  fromEnv,
}: {
  authEnabled: boolean;
  fromEnv: boolean;
}) {
  const { t, lang, setLang } = useI18n();
  const { mode, setMode } = useTheme();
  const { coreStatus, refreshCore } = useLive();
  const toast = useToast();

  const [currentSecret, setCurrentSecret] = useState('');
  const [newSecret, setNewSecret] = useState('');
  const [updatingSecret, setUpdatingSecret] = useState(false);

  const [updateInfo, setUpdateInfo] = useState<CoreUpdateInfo | null>(null);
  const [checkingCore, setCheckingCore] = useState(false);
  const [upgradingCore, setUpgradingCore] = useState(false);
  const [dlMirror, setDlMirror] = useState('');
  const [dlProxy, setDlProxy] = useState('');

  const importRef = useRef<HTMLInputElement | null>(null);

  const handleCheckCore = async () => {
    setCheckingCore(true);
    try {
      const info = await api.coreUpdateCheck(dlProxy, dlMirror);
      setUpdateInfo(info);
      if (info.updateAvailable) {
        toast.info(`${t.settings.coreUpdateFound}: ${info.latestVersion}`);
      } else {
        toast.success(`${t.settings.coreUpToDate} (${info.currentVersion})`);
      }
    } catch (err) {
      toast.error(err instanceof Error ? err.message : 'Check failed');
    } finally {
      setCheckingCore(false);
    }
  };

  const handleUpgradeCore = async () => {
    setUpgradingCore(true);
    try {
      const res = await api.coreUpgrade({
        version: updateInfo?.latestVersion || 'latest',
        proxy: dlProxy,
        mirror: dlMirror,
      });
      await refreshCore();
      toast.success(`${t.settings.coreUpgraded}: ${res.newVersion}`);
      await handleCheckCore();
    } catch (err) {
      toast.error(err instanceof Error ? err.message : 'Upgrade failed');
    } finally {
      setUpgradingCore(false);
    }
  };

  const handleChangeSecret = async (e: React.FormEvent) => {
    e.preventDefault();
    setUpdatingSecret(true);
    try {
      await api.changeSecret(currentSecret, newSecret);
      setCurrentSecret('');
      setNewSecret('');
      toast.success(t.settings.updateSecret);
    } catch (err) {
      toast.error(err instanceof Error ? err.message : 'Update failed');
    } finally {
      setUpdatingSecret(false);
    }
  };

  const handleImport = async (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (!file) return;
    try {
      const parsed = JSON.parse(await file.text());
      const res = await api.importBackup(parsed);
      await refreshCore();
      if (res.reloadError) {
        toast.error(res.reloadError);
      } else {
        toast.success(t.settings.importBackup);
      }
    } catch (err) {
      toast.error(err instanceof Error ? err.message : 'Import failed');
    } finally {
      e.target.value = '';
    }
  };

  return (
    <div className="grid grid-cols-1 lg:grid-cols-2 gap-5">
      {/* Appearance & Language */}
      <Card className="space-y-5">
        <div className="flex items-center gap-2.5">
          <div className="w-9 h-9 rounded-xl bg-[var(--accent-soft)] text-[var(--accent-text)] flex items-center justify-center">
            <Palette className="w-4 h-4" />
          </div>
          <h2 className="text-base font-bold">{t.settings.appearance}</h2>
        </div>

        <div className="space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-3">
            <span className="text-sm font-medium">{t.settings.theme}</span>
            <SegmentedControl<ThemeMode>
              value={mode}
              onChange={setMode}
              options={[
                { value: 'light', label: t.app.themeLight },
                { value: 'dark', label: t.app.themeDark },
                { value: 'system', label: t.app.themeSystem },
              ]}
            />
          </div>

          <div className="flex flex-wrap items-center justify-between gap-3 pt-3 border-t border-[var(--border-subtle)]">
            <span className="text-sm font-medium inline-flex items-center gap-2">
              <Languages className="w-4 h-4 text-[var(--text-muted)]" />
              {t.settings.language}
            </span>
            <SegmentedControl<'zh' | 'en'>
              value={lang}
              onChange={setLang}
              options={[
                { value: 'zh', label: '简体中文' },
                { value: 'en', label: 'English' },
              ]}
            />
          </div>
        </div>
      </Card>

      {/* About & Versions */}
      <Card className="space-y-5">
        <div className="flex items-center gap-2.5">
          <div className="w-9 h-9 rounded-xl bg-emerald-500/12 text-emerald-600 dark:text-emerald-400 flex items-center justify-center">
            <Server className="w-4 h-4" />
          </div>
          <h2 className="text-base font-bold">{t.settings.about}</h2>
        </div>

        <dl className="grid grid-cols-2 gap-3 text-sm">
          <div className="fl-tonal p-3">
            <dt className="text-xs text-[var(--text-muted)]">{t.settings.concordCore}</dt>
            <dd className="font-mono font-semibold mt-1">{coreStatus?.concordVersion || '—'}</dd>
          </div>
          <div className="fl-tonal p-3">
            <dt className="text-xs text-[var(--text-muted)]">{t.settings.controlPlane}</dt>
            <dd className="font-mono font-semibold mt-1">{coreStatus?.controlVersion || '—'}</dd>
          </div>
          <div className="fl-tonal p-3">
            <dt className="text-xs text-[var(--text-muted)]">{t.settings.platform}</dt>
            <dd className="font-mono font-semibold mt-1">{coreStatus?.platform || '—'}</dd>
          </div>
          <div className="fl-tonal p-3">
            <dt className="text-xs text-[var(--text-muted)]">{t.settings.coreAddr}</dt>
            <dd className="font-mono font-semibold mt-1">{coreStatus?.coreAddr || '—'}</dd>
          </div>
        </dl>
      </Card>

      {/* Persisted Concord Core Updater */}
      <Card className="lg:col-span-2 space-y-4">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div className="flex items-center gap-2.5">
            <div className="w-9 h-9 rounded-xl bg-emerald-500/12 text-emerald-600 dark:text-emerald-400 flex items-center justify-center">
              <ArrowUpCircle className="w-4 h-4" />
            </div>
            <div>
              <h2 className="text-base font-bold">{t.settings.coreUpdateTitle}</h2>
              <p className="text-xs text-[var(--text-muted)] mt-0.5">{t.settings.coreUpdateDesc}</p>
            </div>
          </div>

          <div className="flex items-center gap-2">
            <Button
              variant="secondary"
              disabled={checkingCore || upgradingCore}
              onClick={handleCheckCore}
            >
              <RefreshCw className={`w-4 h-4 ${checkingCore ? 'animate-spin' : ''}`} />
              {t.settings.checkUpdate}
            </Button>
            <Button
              variant="primary"
              disabled={upgradingCore || checkingCore}
              onClick={handleUpgradeCore}
            >
              <ArrowUpCircle className="w-4 h-4" />
              {upgradingCore
                ? t.settings.upgradingCore
                : updateInfo?.updateAvailable
                ? `${t.settings.upgradeCore} (${updateInfo.latestVersion})`
                : t.settings.installLatestCore}
            </Button>
          </div>
        </div>

        <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
          <Input
            value={dlMirror}
            onChange={(e) => setDlMirror(e.target.value)}
            placeholder={t.settings.mirrorPlaceholder}
            className="font-mono text-xs"
          />
          <Input
            value={dlProxy}
            onChange={(e) => setDlProxy(e.target.value)}
            placeholder={t.settings.proxyPlaceholder}
            className="font-mono text-xs"
          />
        </div>

        {updateInfo && (
          <div className="fl-tonal p-4 space-y-2 text-xs">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-2 font-mono">
                <CheckCircle2
                  className={`w-4 h-4 ${
                    updateInfo.updateAvailable ? 'text-amber-500' : 'text-emerald-500'
                  }`}
                />
                <span>{updateInfo.currentVersion}</span>
                <span>→</span>
                <span className="font-bold">{updateInfo.latestVersion}</span>
              </div>
              {updateInfo.releaseUrl && (
                <a
                  href={updateInfo.releaseUrl}
                  target="_blank"
                  rel="noreferrer"
                  className="inline-flex items-center gap-1 text-[var(--accent-text)] font-medium hover:underline"
                >
                  Release Notes <ExternalLink className="w-3.5 h-3.5" />
                </a>
              )}
            </div>
            <div className="text-[11px] font-mono text-[var(--text-muted)]">
              {updateInfo.corePath} · {updateInfo.assetName}
            </div>
            {updateInfo.releaseNotes && (
              <pre className="mt-2 max-h-40 overflow-auto text-[11px] font-mono whitespace-pre-wrap text-[var(--text-secondary)] border-t border-[var(--border-subtle)] pt-2">
                {updateInfo.releaseNotes}
              </pre>
            )}
          </div>
        )}
      </Card>

      {/* Security / Secret */}
      {authEnabled && (
        <Card className="space-y-4">
          <div className="flex items-center gap-2.5">
            <div className="w-9 h-9 rounded-xl bg-amber-500/15 text-amber-600 dark:text-amber-400 flex items-center justify-center">
              <KeyRound className="w-4 h-4" />
            </div>
            <h2 className="text-base font-bold">{t.settings.security}</h2>
          </div>

          {fromEnv && (
            <div className="text-xs text-amber-700 dark:text-amber-300 bg-amber-500/10 border border-amber-500/20 rounded-xl p-3 leading-relaxed">
              {t.settings.envSecretNotice}
            </div>
          )}

          <form onSubmit={handleChangeSecret} className="space-y-3">
            <div className="space-y-1">
              <label className="text-xs font-medium text-[var(--text-secondary)]">
                {t.settings.currentSecret}
              </label>
              <Input
                type="password"
                required
                value={currentSecret}
                onChange={(e) => setCurrentSecret(e.target.value)}
              />
            </div>
            <div className="space-y-1">
              <label className="text-xs font-medium text-[var(--text-secondary)]">
                {t.settings.newSecret}
              </label>
              <Input
                type="password"
                required
                minLength={6}
                value={newSecret}
                onChange={(e) => setNewSecret(e.target.value)}
              />
            </div>
            <Button type="submit" variant="primary" disabled={updatingSecret}>
              {t.settings.updateSecret}
            </Button>
          </form>
        </Card>
      )}

      {/* Backup & Restore */}
      <Card className="space-y-4 flex flex-col justify-between">
        <div className="space-y-3">
          <div className="flex items-center gap-2.5">
            <div className="w-9 h-9 rounded-xl bg-sky-500/12 text-sky-600 dark:text-sky-400 flex items-center justify-center">
              <Download className="w-4 h-4" />
            </div>
            <h2 className="text-base font-bold">{t.settings.backup}</h2>
          </div>
          <p className="text-xs text-[var(--text-secondary)] leading-relaxed">
            {t.settings.backupDesc}
          </p>
        </div>

        <div className="flex flex-wrap items-center gap-3 pt-2">
          <a
            href="/api/v1/backup/export"
            className="inline-flex items-center gap-2 px-4 py-2 rounded-xl bg-[var(--accent)] hover:bg-[var(--accent-hover)] text-white text-sm font-medium transition-colors"
          >
            <Download className="w-4 h-4" />
            {t.settings.exportBackup}
          </a>
          <Button variant="secondary" onClick={() => importRef.current?.click()}>
            <Upload className="w-4 h-4" />
            {t.settings.importBackup}
          </Button>
          <input
            ref={importRef}
            type="file"
            accept=".json"
            className="hidden"
            onChange={handleImport}
          />
        </div>
      </Card>
    </div>
  );
}
