// the `implements` clause is a comma separated list, and it ends at the brace that
// opens the body. one type extent stopped at the first `,`, so `class Entry
// implements Named, Sized` ended at `Named` and lost its body with no unknown node
// to show for it: the class still linted and not one member of it was read
export interface Named {
  readonly name: string;
}

export interface Sized {
  readonly size: number;
}

export interface Labelled<Label> {
  readonly label: Label;
}

export class Entry implements Named, Sized, Labelled<string> {
  name = "entry";
  size = 1;
  label = "entry";
}

// a heritage entry is a type reference with type arguments of its own, and the
// second entry is where the list carries on
export class Wrapped<Label> implements Named, Labelled<Label> {
  name = "wrapped";
  declare readonly label: Label;
}

// a type parameter's constraint is any type at all, and a template literal type is
// one: the list closes on its own `>` rather than running on into the body
export class Keyed<Ident extends `id-${string}`> implements Named {
  name = "keyed";
  declare readonly key: Ident;
}
