const RECOVERY_AUTH_KEYS = [
  "access_token",
  "code",
  "error",
  "error_code",
  "error_description",
  "expires_at",
  "expires_in",
  "refresh_token",
  "token_hash",
  "token_type",
  "type",
];

export const PASSWORD_RESET_REQUEST_COOLDOWN_MS = 60_000;
export const PASSWORD_RESET_EMAIL_LIMIT_COOLDOWN_MS = 60 * 60_000;

export const classifyPasswordResetRequestError = (error) => {
  const status = Number(error?.status ?? error?.statusCode ?? 0);
  const code = String(error?.code ?? error?.error_code ?? "").toLowerCase();
  const message = String(error?.message ?? error?.error_description ?? "").toLowerCase();
  const signal = `${code} ${message}`;

  if (/over_email_send_rate_limit|email[_ -]?rate[_ -]?limit|rate[_ -]?limit.*email/.test(signal)) return "email_rate_limit";
  if (status === 429 || /rate[_ -]?limit|too many requests|over_request_rate_limit|security purposes/.test(signal)) return "request_rate_limit";
  if (/captcha|challenge verification/.test(signal)) return "captcha";
  if (/email.*not.*authorized|email_address_not_authorized|team member/.test(signal)) return "email_not_authorized";
  if (/failed to fetch|fetch failed|network request|networkerror|load failed|timed? ?out|connection/.test(signal)) return "network";
  if (status >= 500 || /error sending recovery email|smtp|mailer|email provider|sending.*email/.test(signal)) return "provider";
  return "unknown";
};

const parseUrl = (value) => {
  try {
    return new URL(value, "https://fish-management.invalid");
  } catch {
    return null;
  }
};

const authHashParams = (hash) => {
  const raw = String(hash || "").replace(/^#/, "");
  // Application routes use hashes such as #/portal/... and are not auth data.
  if (!raw || raw.startsWith("/")) return null;
  return new URLSearchParams(raw);
};

export const isPasswordRecoveryUrl = (value) => {
  const url = parseUrl(value);
  if (!url) return false;
  if (url.searchParams.get("type") === "recovery") return true;
  return authHashParams(url.hash)?.get("type") === "recovery";
};

export const passwordRecoveryRedirectUrl = (locationLike) => {
  const origin = String(locationLike?.origin || "").replace(/\/$/, "");
  const pathname = String(locationLike?.pathname || "/");
  return `${origin}${pathname.startsWith("/") ? pathname : `/${pathname}`}`;
};

export const sanitizedPasswordRecoveryPath = (value, force = false) => {
  const url = parseUrl(value);
  if (!url) return "/";

  const hashParams = authHashParams(url.hash);
  const recoverySignal =
    url.searchParams.get("type") === "recovery" ||
    hashParams?.get("type") === "recovery";

  if (force || recoverySignal) {
    for (const key of RECOVERY_AUTH_KEYS) url.searchParams.delete(key);
    if (hashParams && (force || hashParams.get("type") === "recovery")) {
      url.hash = "";
    }
  }

  return `${url.pathname}${url.search}${url.hash}` || "/";
};

export const clearPasswordRecoveryLocation = ({ locationLike, historyLike, force = false } = {}) => {
  if (!locationLike || !historyLike?.replaceState) return false;
  const current = locationLike.href || `${locationLike.origin || ""}${locationLike.pathname || "/"}${locationLike.search || ""}${locationLike.hash || ""}`;
  if (!force && !isPasswordRecoveryUrl(current)) return false;
  historyLike.replaceState(null, "", sanitizedPasswordRecoveryPath(current, force));
  return true;
};
