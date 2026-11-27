// `private client!: Client` declares a field whose value is assigned somewhere the
// declaration cannot see. the `!` is a token of its own beside the name, and the
// front-end used to leave it unknown, which took the annotation after it with it
export class Session {
  private client!: Session;
  #secret!: string;

  attach(client: Session): void {
    this.client = client;
  }

  reveal(): string {
    return this.#secret;
  }
}

export const session = new Session();
