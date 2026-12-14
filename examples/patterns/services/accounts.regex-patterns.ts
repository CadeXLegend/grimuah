export const AccountPatterns = Object.freeze({
  /** matches one email address, two capture groups either side of the at sign */
  email: /^([^@\s]+)@([^@\s]+)$/,

  /** matches a uuid v4, no capture groups */
  id: /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/,
} as const);
