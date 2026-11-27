// a private member is named `#` and the word after it, which is one node where
// the front-end used to leave the `#` unknown: the declaration, the `this.#count`
// that reads it, the `other.#count` a sibling instance is read through, and the
// `#sealed in` test are each code a rule has to reach
export class Counter {
  #count = 0;

  increment(): void {
    this.#count = this.#count + 1;
  }

  restart(): void {
    this.#reset();
  }

  read(other: Counter): number {
    return other.#count;
  }

  #reset(): void {
    this.#count = 0;
  }
}

// a private name is only visible to the body that declares it, so the operator
// that asks whether one is present sits beside the field it names
export class Guard {
  static #sealed = false;

  static holds(key: object): boolean {
    return #sealed in key;
  }

  static isSealed(): boolean {
    return Guard.#sealed;
  }
}

export const counter = new Counter();
