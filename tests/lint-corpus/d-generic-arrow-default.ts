// a default type parameter belongs to the type parameter list, so the `<` still
// opens a generic arrow rather than a type assertion
export const identity = <T = unknown>(value: T): T => value;

// the same list on a function declaration
export function firstValue<T = unknown>(values: readonly T[]): T {
  return values[0];
}
