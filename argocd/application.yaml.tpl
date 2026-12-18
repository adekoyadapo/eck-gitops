apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: "${ARGOCD_APP_NAME:-eck-gitops}"
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: eck-gitops
  source:
    repoURL: "${GITOPS_REPO_URL}"
    targetRevision: "${TARGET_REVISION:-main}"
    path: charts/eck-stack
  destination:
    server: https://kubernetes.default.svc
    namespace: "${STACK_NAMESPACE:-default}"
  syncPolicy:
    syncOptions:
      - CreateNamespace=true
