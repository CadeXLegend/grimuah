// a static block is a declaration of its own over a `Block`, so the statements
// inside it are code a rule has to reach. the front-end used to read the `static`
// as a member modifier and the brace that follows it as an unknown member, which
// left `register` a name nothing called
function register(name: string): void {
  void name;
}

export class Registry {
  static ready = false;
  static entries: ReadonlyArray<string> = [];

  static {
    register("registry");
    Registry.ready = true;
  }

  static {
    register("second");
  }
}

// a static block is also where a class reaches a private name that its own
// instance members never see
export class Lazy {
  static #warm = false;

  static {
    Lazy.#warm = true;
  }

  static isWarm(): boolean {
    return Lazy.#warm;
  }
}
