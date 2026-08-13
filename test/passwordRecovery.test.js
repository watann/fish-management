import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import {
  classifyPasswordResetRequestError,
  isPasswordRecoveryUrl,
  PASSWORD_RESET_EMAIL_LIMIT_COOLDOWN_MS,
  PASSWORD_RESET_REQUEST_COOLDOWN_MS,
  passwordRecoveryRedirectUrl,
  sanitizedPasswordRecoveryPath,
} from "../src/services/passwordRecovery.js";

const app = fs.readFileSync(new URL("../src/App.jsx", import.meta.url), "utf8");

test("password recovery links are detected in Supabase hash and query formats", () => {
  assert.equal(isPasswordRecoveryUrl("https://fish.example/#access_token=secret&type=recovery"), true);
  assert.equal(isPasswordRecoveryUrl("https://fish.example/?token_hash=secret&type=recovery"), true);
  assert.equal(isPasswordRecoveryUrl("https://fish.example/#/portal/customer/upload"), false);
  assert.equal(isPasswordRecoveryUrl("https://fish.example/?receiptShare=abc"), false);
});

test("recovery callback credentials are removed without discarding app query state", () => {
  const clean = sanitizedPasswordRecoveryPath(
    "https://fish.example/?receiptShare=abc&type=recovery#access_token=secret&refresh_token=private&type=recovery"
  );
  assert.equal(clean, "/?receiptShare=abc");
  assert.equal(clean.includes("secret"), false);
  assert.equal(clean.includes("private"), false);
});

test("the reset request redirects back to the current deployed application path", () => {
  assert.equal(
    passwordRecoveryRedirectUrl({ origin: "https://fish.example/", pathname: "/" }),
    "https://fish.example/"
  );
  assert.equal(
    passwordRecoveryRedirectUrl({ origin: "https://fish.example", pathname: "operations" }),
    "https://fish.example/operations"
  );
});

test("password reset request failures are safely categorized", () => {
  assert.equal(classifyPasswordResetRequestError({ status: 429 }), "request_rate_limit");
  assert.equal(classifyPasswordResetRequestError({ code: "over_request_rate_limit" }), "request_rate_limit");
  assert.equal(classifyPasswordResetRequestError({ code: "over_email_send_rate_limit" }), "email_rate_limit");
  assert.equal(classifyPasswordResetRequestError({ code: "captcha_failed" }), "captcha");
  assert.equal(classifyPasswordResetRequestError({ message: "Email address not authorized" }), "email_not_authorized");
  assert.equal(classifyPasswordResetRequestError({ message: "Failed to fetch" }), "network");
  assert.equal(classifyPasswordResetRequestError({ status: 500, message: "Error sending recovery email" }), "provider");
  assert.equal(classifyPasswordResetRequestError({ message: "Something else" }), "unknown");
});

test("the resend cooldown matches Supabase's per-user recovery window", () => {
  assert.equal(PASSWORD_RESET_REQUEST_COOLDOWN_MS, 60_000);
  assert.equal(PASSWORD_RESET_EMAIL_LIMIT_COOLDOWN_MS, 3_600_000);
  assert.match(app, /disabled=\{resetBusy \|\| resetCooldownSeconds > 0\}/);
  assert.match(app, /fish-password-reset-cooldown-until/);
});

test("the app handles the recovery event before normal authenticated routing", () => {
  assert.match(app, /event === "PASSWORD_RECOVERY"/);
  assert.match(app, /passwordRecoveryState === "ready"[\s\S]*?<PasswordRecovery/);
  assert.match(app, /supabase\.auth\.updateUser\(\{ password \}\)/);
  assert.match(app, /supabase\.auth\.signOut\(\{ scope: "local" \}\)/);
  assert.match(app, /supabase\.auth\.resetPasswordForEmail\(email/);
});
