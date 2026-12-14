import { AccountPatterns } from "./accounts.regex-patterns.ts";
import { AccountStatus } from "./accounts.config.ts";
import type { Account } from "./accounts.types.ts";

export const isActive = (account: Account): boolean =>
  account.status === AccountStatus.Active;

export const hasValidEmail = (account: Account): boolean =>
  AccountPatterns.email.test(account.email);

export const close = (account: Account): Account => ({
  ...account,
  status: AccountStatus.Closed,
});
