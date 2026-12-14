import { test } from "node:test";
import assert from "node:assert/strict";

import { AccountStatus } from "./accounts.config.ts";
import { close, hasValidEmail, isActive } from "./accounts.service.ts";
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

test("closing an account keeps the identity it had", () => {
  const closed = close(account);
  assert.equal(closed.status, AccountStatus.Closed);
  assert.equal(closed.id, account.id);
});
