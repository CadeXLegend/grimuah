import { Panel } from "./panel";

// a self-closing element is the whole arrow body, and the lexer keeps no token
// for it: the body reaches the parser as a `;`, and the element is read back from
// the source between it and the `=>`
export const Decoration = (): unknown => <hr />;
export const Wrapper = (): unknown => <Panel.Content />;

// the same erasure with the element as one operand: nothing is left between `&&`
// and the `;` for the right hand side
export const decorated = (flagged: boolean): unknown => flagged && <Panel />;
