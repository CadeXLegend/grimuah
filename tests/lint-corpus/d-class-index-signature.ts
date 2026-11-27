// `[key: string]: unknown` declares a signature rather than a computed name: the
// bracket holds a parameter, so a word is followed by that parameter's own `:`.
// the front-end used to read the `]` and the `:` after it as two unknown members,
// and every member after them was skipped with them
export class Bag {
  [key: string]: unknown;

  name = "bag";

  count = 0;
}

// a readonly signature, and one whose annotation is a type the front-end keeps as
// an extent rather than a node
export class Scores {
  readonly [key: string]: ReadonlyArray<number>;

  first = [1, 2];
}
