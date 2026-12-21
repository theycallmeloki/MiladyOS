FROM golang:1.27-bookworm AS build
COPY main.go /src/main.go
WORKDIR /src
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o /credprovider main.go

FROM scratch
COPY --from=build /credprovider /credprovider
ENTRYPOINT ["/credprovider"]
