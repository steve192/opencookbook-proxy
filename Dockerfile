FROM nginx:1.31.11
ENV NGINX_ENVSUBST_TEMPLATE_SUFFIX=.conf
ENV NGINX_ENVSUBST_OUTPUT_DIR=/etc/nginx
# Has the base image put the name servers of /etc/resolv.conf into NGINX_LOCAL_RESOLVERS.
ENV NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1
ENV DEBUG_MODE=false
ENV MAX_UPLOAD_SIZE_MB=30
# Reverse proxies in front of this one; see README.
ENV PROXY_HOPS=0
COPY --chmod=755 proxy-hops.sh /docker-entrypoint.d/15-proxy-hops.sh
COPY nginx.conf /etc/nginx/templates/nginx.conf.conf
HEALTHCHECK --interval=30s --timeout=3s --start-period=30s --start-interval=1s \
  CMD curl -sf -o /dev/null http://127.0.0.1:8081/ || exit 1
