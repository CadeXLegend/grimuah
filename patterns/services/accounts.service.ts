import { fromUndefined, type Outcome } from "../../src/templates/outcome.ts";

import { AccountPatterns } from "./accounts.regex-patterns.ts";
import { AccountFailureReason, AccountStatus } from "./accounts.config.ts";
import type { Account } from "./accounts.types.ts";

export const isActive = (account: Account): boolean =>
  account.status === AccountStatus.Active;

export const hasValidEmail = (account: Account): boolean =>
  AccountPatterns.email.test(account.email);

export const close = (
  account: Account,
): Outcome<AccountFailureReason, Account> =>
  account.status === AccountStatus.Closed
    ? { succeeded: false, reason: AccountFailureReason.AlreadyClosed }
    : { succeeded: true, result: { ...account, status: AccountStatus.Closed } };

export const findAccount = (
  accounts: readonly Account[],
  id: string,
): Outcome<AccountFailureReason, Account> =>
  fromUndefined(
    accounts.find((candidate) => candidate.id === id),
    AccountFailureReason.NotFound,
  );
