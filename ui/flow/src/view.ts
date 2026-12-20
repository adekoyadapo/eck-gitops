import { createContext, useContext } from 'react';
import type { FlowEvent, FlowState, ReplayMeta, RunState } from './contract.ts';
import type { ObservedAction } from './lib/derive.ts';

export type Mode = 'live' | 'replay';

/** Everything the screen shows at one instant, whether live or from a replay. */
export interface View {
  mode: Mode;
  flow: string | null;
  state: FlowState;
  run: RunState | null;
  events: readonly FlowEvent[];
  observed: readonly ObservedAction[];
  /** Wall-clock time of the instant shown (ms since epoch). */
  now: number;
  replay: ReplayMeta | null;
}

export const ViewContext = createContext<View | null>(null);

export function useView(): View {
  const v = useContext(ViewContext);
  if (!v) throw new Error('useView outside ViewContext');
  return v;
}
