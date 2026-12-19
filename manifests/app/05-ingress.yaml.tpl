apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: search-demo
  namespace: ${APP_NAMESPACE}
  labels:
    app.kubernetes.io/name: search-demo
    app.kubernetes.io/part-of: eck-gitops
spec:
  ingressClassName: nginx
  rules:
    - host: ${APP_HOST}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: search-demo
                port:
                  number: 8080
