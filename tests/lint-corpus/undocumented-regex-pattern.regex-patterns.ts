/** matches a slug, one capture group per word */
export const documented = /^[a-z]+(?:-[a-z]+)*$/;

export const undocumented = /^[0-9]+$/;

/** */
export const emptyBlock = /^[A-Z]+$/;

/**
 *
 */
export const emptyGutter = /^[a-z]+$/;

/**
 * matches a uuid
 */
export const multiline = /^[0-9a-f]{8}$/;

// a line comment is not a JSDoc block
export const lineComment = /^[a-z]+$/;

export const Patterns = {
  /** matches an email */
  email: /^[^@]+@[^@]+$/,
  uuid: /^[0-9a-f-]+$/,
};

/** documents the table, not each member */
export const Table = {
  first: /^a$/,
};
