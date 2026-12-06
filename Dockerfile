# Imagen ligera de Node.js 20
FROM node:20-alpine

ENV NODE_ENV=production
WORKDIR /app

# Dependencias primero: aprovecha la caché de capas de Docker
COPY package.json package-lock.json ./
RUN npm ci --omit=dev

# Código de la aplicación y cliente web
COPY src ./src
COPY public ./public

# Carpeta de almacenamiento (efímera: se pierde al reiniciar el contenedor)
RUN mkdir -p /app/storage && chown -R node:node /app
ENV PORT=8080 \
    STORAGE_DIR=/app/storage

# No ejecutar como root
USER node
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD wget -qO- http://localhost:${PORT}/api/health || exit 1

CMD ["node", "src/server.js"]
