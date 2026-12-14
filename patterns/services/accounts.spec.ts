import { test } from "node:test";
import assert from "node:assert/strict";

import {
  AccountFailureReason,
  AccountStatus,
} from "./accounts.config.ts";
import {
  close,
  findAccount,
  hasValidEmail,
  isActive,
} from "./accounts.service.ts";
import type { Account } from "./accounts.types.ts";

const account: Account = {
  id: "0f1e2d3c-4b5a-4678-9abc-def012345678",
  email: "operator@grimuah.dev",
  status: AccountStatus.Active,
};

test("an active account reports itself as active", () => {
  assert.ok(isActive(account));
});

test("the email named by the fixture passes the documented pattern", () => {
  assert.ok(hasValidEmail(account));
});

test("closing an active account returns the closed account", () => {
  const outcome = close(account);
  if (!outcome.succeeded) {
    assert.fail("closing an active account should succeed");
  }
  assert.equal(outcome.result.status, AccountStatus.Closed);
});

test("closing an account that is already closed reports the reason", () => {
  const outcome = close({ ...account, status: AccountStatus.Closed });
  if (outcome.succeeded) {
    assert.fail("closing a closed account should fail");
  }
  assert.equal(outcome.reason, AccountFailureReason.AlreadyClosed);
});

test("an unknown id reports a reason rather than returning undefined", () => {
  const outcome = findAccount([account], "not-a-known-id");
  if (outcome.succeeded) {
    assert.fail("an unknown id should not resolve");
  }
  assert.equal(outcome.reason, AccountFailureReason.NotFound);
});
