FROM golang:1.27.1-alpine

WORKDIR /app

# curl: registro en Consul (scripts/consul-register.sh)
RUN apk add --no-cache curl

RUN go install github.com/air-verse/air@latest

COPY . .

RUN go mod download

EXPOSE 8080

CMD ["air", "-c", ".air.toml"]
