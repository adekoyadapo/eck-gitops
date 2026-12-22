import { FileCode, Network, ScanSearch, Server, SquareTerminal, UserRound, CircleHelp, type LucideIcon } from 'lucide-react';
import type { Actor } from '../contract.ts';
import elastic from '../assets/logos/elastic.svg';
import elasticsearch from '../assets/logos/elasticsearch.svg';
import kibana from '../assets/logos/kibana.svg';
import kubernetes from '../assets/logos/kubernetes.svg';
import helm from '../assets/logos/helm.svg';
import argocd from '../assets/logos/argocd.svg';
import git from '../assets/logos/git.svg';
import gitea from '../assets/logos/gitea.svg';
import minio from '../assets/logos/minio.svg';

export const LOGOS = { elastic, elasticsearch, kibana, kubernetes, helm, argocd, git, gitea, minio } as const;
export type LogoName = keyof typeof LOGOS;

const ACTOR_LOGO: Partial<Record<Actor | string, LogoName>> = {
  git: 'git',
  gitea: 'gitea',
  argocd: 'argocd',
  helm: 'helm',
  kubernetes: 'kubernetes',
  'eck-operator': 'elastic',
  'ece-api': 'elastic',
  ece: 'elastic',
  elasticsearch: 'elasticsearch',
  kibana: 'kibana',
  minio: 'minio',
};

const ACTOR_ICON: Partial<Record<Actor | string, LucideIcon>> = {
  engineer: UserRound,
  make: SquareTerminal,
  // kubectl has no mark of its own; the Kubernetes logo already stands for the API server.
  kubectl: FileCode,
  allocators: Server,
  allocator: Server,
  'ece-allocator': Server,
  zones: Server,
  ingress: Network,
  app: ScanSearch,
};

export function Logo({ name, size = 20, className }: { name: LogoName; size?: number; className?: string }) {
  return <img src={LOGOS[name]} width={size} height={size} alt="" aria-hidden="true" className={className} draggable={false} />;
}

/** Actor mark: the product logo where one exists, otherwise an icon from the shared set. */
export function ActorMark({ actor, size = 20 }: { actor: Actor | string | null | undefined; size?: number }) {
  const logo = actor ? ACTOR_LOGO[actor as Actor] : undefined;
  if (logo) return <Logo name={logo} size={size} />;
  const Icon = (actor && ACTOR_ICON[actor as Actor]) || CircleHelp;
  return <Icon size={size} strokeWidth={1.75} aria-hidden="true" />;
}

export function hasLogo(actor: Actor | string | null | undefined): boolean {
  return !!actor && !!ACTOR_LOGO[actor as Actor];
}
