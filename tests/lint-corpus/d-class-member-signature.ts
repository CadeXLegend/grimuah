// a member's own `<...>` list is closed by its `>`, not by whatever a type extent
// would run into. reading it as a type swallowed the parameter list, the return
// annotation and the body, and the member after it started on the `:` the swallow
// stopped at
export class Retrier {
  private readonly deadlineSeconds = 30;

  protected firstOf<T>(candidates: readonly T[]): T {
    return candidates[0];
  }

  protected retryDeadlineSeconds(): number {
    return this.deadlineSeconds;
  }

  protected clearAlarm(): Promise<void> {
    return Promise.resolve();
  }
}

// the same list on a class header, where the swallow ran past the heritage clause
// and the body and stopped at the `=` that follows the class
export class Typed<Value> extends Map<string, Value> {
  protected count(): number {
    return this.size;
  }
}

export const typed: Typed<string> = new Typed<string>();
