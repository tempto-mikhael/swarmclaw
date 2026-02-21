# Use the official Elixir image as a base
FROM elixir:1.15-alpine AS builder

# Set the working directory
WORKDIR /app

# Install build dependencies
RUN apk add --no-cache build-base git

# Install hex and rebar
RUN mix local.hex --force && \
    mix local.rebar --force

# Copy setting files and fetch dependencies
ENV MIX_ENV=prod
COPY mix.exs mix.lock ./
COPY config config

# Fetch deps and compile them FIRST so docker layers are cached
# RUN mix deps.get --only prod
# RUN mix deps.compile

# Since we don't have a mix.lock yet, we'll get deps directly:
RUN mix do deps.get, deps.compile

# Copy the rest of the application code
COPY lib lib

# Compile application
RUN mix compile

# Build a release (If we had releases configured, else we can run normally)
# For this simple setup, we'll just run it with mix in a minimal runner.

FROM elixir:1.15-alpine AS runner

WORKDIR /app
COPY --from=builder /app /app

ENV MIX_ENV=prod
ENV PORT=4000

# Install required runtime dependencies for Erlang crypto/ssl
RUN apk add --no-cache ncurses-libs libstdc++ curl

# Add a non-root user
RUN adduser -D -h /app appuser
RUN chown -R appuser:appuser /app
USER appuser

EXPOSE 4000

ENTRYPOINT ["mix", "run", "--no-halt"]
