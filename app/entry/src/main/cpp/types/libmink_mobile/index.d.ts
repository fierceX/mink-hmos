export interface SessionHandle {
  id: string;
  projectKey: string;
  title?: string;
}

export const init: (
  home: string,
  model: string,
  maxRunning: number,
  pythonStdlibZip?: string,
  iecSocket?: string
) => void;
export const startServer: () => number;
export const probeNativePython: (stdlibZip: string) => string;
export const createSession: (name: string, cwd: string) => SessionHandle;
export const openSession: (id: string, projectKey: string) => void;
export const closeSession: (id: string, projectKey: string) => void;
export const submitTurn: (sessionId: string, projectKey: string, text: string) => void;
export const interrupt: (sessionId: string, projectKey: string) => void;
export const subscribeEvents: (sessionId: string, projectKey: string) => void;
export const drainEvents: (sessionId: string) => string[];
export const version: () => string;
