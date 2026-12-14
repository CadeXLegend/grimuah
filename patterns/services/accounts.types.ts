import type { AccountStatus } from "./accounts.config.ts";

export type Account = {
  readonly id: string;
  readonly email: string;
  readonly status: AccountStatus;
};
