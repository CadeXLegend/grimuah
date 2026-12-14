export const AccountStatus = Object.freeze({
  Active: "Active",
  Suspended: "Suspended",
  Closed: "Closed",
} as const);

export type AccountStatus = (typeof AccountStatus)[keyof typeof AccountStatus];

export const AccountFailureReason = Object.freeze({
  NotFound: "NotFound",
  AlreadyClosed: "AlreadyClosed",
} as const);

export type AccountFailureReason =
  (typeof AccountFailureReason)[keyof typeof AccountFailureReason];
