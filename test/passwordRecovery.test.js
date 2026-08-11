import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import {
  isPasswordRecoveryUrl,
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

test("the app handles the recovery event before normal authenticated routing", () => {
  assert.match(app, /event === "PASSWORD_RECOVERY"/);
  assert.match(app, /passwordRecoveryState === "ready"[\s\S]*?<PasswordRecovery/);
  assert.match(app, /supabase\.auth\.updateUser\(\{ password \}\)/);
  assert.match(app, /supabase\.auth\.signOut\(\{ scope: "local" \}\)/);
  assert.match(app, /supabase\.auth\.resetPasswordForEmail\(email/);
});
