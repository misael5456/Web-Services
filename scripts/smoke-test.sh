#!/usr/bin/env bash
# Prueba rápida de la API desplegada.
# Uso: ./scripts/smoke-test.sh https://mi-servicio.example.com [API_KEY]
set -u
URL="${1:?Uso: $0 URL_BASE [API_KEY]}"
URL="${URL%/}"
KEY="${2:-}"
H=()
[ -n "$KEY" ] && H=(-H "x-api-key: $KEY")

ok=0; fail=0
check() { # check "descripcion" esperado codigo_real
  if [ "$2" = "$3" ]; then printf "  OK    %-34s %s\n" "$1" "$3"; ok=$((ok+1))
  else printf "  FALLA %-34s esperado %s, recibido %s\n" "$1" "$2" "$3"; fail=$((fail+1)); fi
}
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 60 "$@"; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
echo "prueba de humo $(date +%s)" > "$TMP/smoke-test.txt"
printf 'x' > "$TMP/malo.exe"

echo "Probando $URL"
check "GET /api/health"                 200 "$(code "$URL/api/health")"
[ -n "$KEY" ] && check "GET /api/files sin API key" 401 "$(code "$URL/api/files")"
check "GET /api/files"                  200 "$(code "${H[@]}" "$URL/api/files")"
code "${H[@]}" -X DELETE "$URL/api/files/smoke-test.txt" >/dev/null   # limpieza previa
check "POST subir archivo"              201 "$(code "${H[@]}" -F "file=@$TMP/smoke-test.txt" "$URL/api/files")"
check "POST duplicado"                  409 "$(code "${H[@]}" -F "file=@$TMP/smoke-test.txt" "$URL/api/files")"
check "GET descargar"                   200 "$(code "${H[@]}" "$URL/api/files/smoke-test.txt")"
check "HEAD metadatos"                  200 "$(code "${H[@]}" -I "$URL/api/files/smoke-test.txt")"
check "PUT reemplazar"                  200 "$(code "${H[@]}" -X PUT -H 'Content-Type: text/plain' --data-binary 'v2' "$URL/api/files/smoke-test.txt")"
check "PATCH renombrar"                 200 "$(code "${H[@]}" -X PATCH -H 'Content-Type: application/json' -d '{"name":"smoke-test-2.txt"}' "$URL/api/files/smoke-test.txt")"
check "DELETE eliminar"                 204 "$(code "${H[@]}" -X DELETE "$URL/api/files/smoke-test-2.txt")"
check "GET inexistente"                 404 "$(code "${H[@]}" "$URL/api/files/no-existe.txt")"
check "PUT extension no permitida"      415 "$(code "${H[@]}" -X PUT --data-binary x "$URL/api/files/malo.exe")"
check "GET ruta manipulada"             400 "$(code "${H[@]}" "$URL/api/files/..%2Fsecret.txt")"

echo "Resultado: $ok correctas, $fail con falla"
[ "$fail" -eq 0 ]
