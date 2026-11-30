# The Flutter web app, prebuilt into deploy/web by deploy/build_web.sh (Flutter is
# not needed to run it), served by nginx with the API proxied at /v1.
FROM nginx:1.27-alpine
COPY deploy/nginx.conf /etc/nginx/conf.d/default.conf
COPY deploy/web /usr/share/nginx/html
EXPOSE 3000
