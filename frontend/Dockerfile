FROM node:22-alpine AS builder



WORKDIR /app

# ARG : is to specify a build-time variable that can be passed during the build process, in this project we used vite
#since we are using an traefik ingress on kuberntes, the backend service is only reachable on /api endpoint
ARG VITE_API_URL=/api 
ENV VITE_API_URL=$VITE_API_URL

COPY package*.json ./
RUN npm ci

COPY . .
RUN npm run build

FROM nginxinc/nginx-unprivileged:1.31-alpine

# the base image runs as user 101: switch to root only to install security fixes, then back
# switch to root to upgrade the packages of the base image
# upgrade, no cache
# swith back to user 101
USER root 
RUN apk upgrade --no-cache
USER 101

COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=builder /app/dist /usr/share/nginx/html


# initially i exposed port 80, but due to security context on the container level of kubernetes, the pod is set to run as NonRoot: and on linux ports under 1024 are reserved for root user, solution, use the new nginx unprivileged image, and expose a new port of 8080
EXPOSE 8080 

# expose: is just for documentation, it doesn't expose anything in real life.
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD wget --quiet --tries=1 --spider http://localhost:8080/healthz || exit 1

CMD ["nginx", "-g", "daemon off;"]
