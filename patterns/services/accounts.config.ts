export const AccountStatus = Object.freeze({
  Active: "Active",
  Suspended: "Suspended",
  Closed: "Closed",
} as const);

export type AccountStatus = (typeof AccountStatus)[keyof typeof AccountStatus];
