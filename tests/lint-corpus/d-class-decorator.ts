// a decorator is a node in the decorated declaration's own modifiers, and the
// expression inside it is where every name it mentions lives. the front-end used
// to read the declaration after the `@` and drop the expression, so `sealed` here
// was a name nothing in the file mentioned
function sealed(value: unknown): void {
  void value;
}

function tagged(label: string): (value: unknown) => void {
  return function (value: unknown): void {
    void value;
    void label;
  };
}

// a class decorator, a decorator written above an exported class, and a member
// decorator on a field and on a method
@sealed
export class Plain {
  @tagged("field")
  name = "plain";

  @tagged("method")
  run(): number {
    return 1;
  }
}

@tagged("registry")
export class Tagged {
  count = 0;
}

// decorators stack, and each one is a node of its own
@sealed
@tagged("stacked")
export class Stacked {
  label = "stacked";
}
