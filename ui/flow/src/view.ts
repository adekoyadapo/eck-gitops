import { createContext, useContext } from 'react';
import type { FlowEvent, FlowState, ReplayMeta, RunState } from './contract.ts';
import type { AppReading, ObservedAction } from './lib/derive.ts';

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
  /** The app reading, with rates from the change in its counters over a recent window. */
  app: AppReading;
  /** Replay only: jump to where a step of the shown run started. */
  seekStep?: (stepId: string) => void;
  /** Replay only: steps of the shown run that have a start to jump to. */
  seekable?: ReadonlySet<string>;
  /** Playback speed (1 when live). */
  speed: number;
}

export const ViewContext = createContext<View | null>(null);

export function useView(): View {
  const v = useContext(ViewContext);
  if (!v) throw new Error('useView outside ViewContext');
  return v;
}
