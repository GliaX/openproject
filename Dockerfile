# Custom OpenProject image = upstream all-in-one + the
# openproject-meeting_markdown_export plugin + the iCal VTODO export patch.
#
# We layer the plugin onto the PINNED upstream image and `bundle install`
# against the upstream Gemfile.lock (kept in the image, NOT shipped here).
# Bundler converges on the locked versions and only adds the plugin, so rails
# stays at the version shipped/supported by the pinned OpenProject base image.
FROM openproject/openproject:18.0.3

# The published runtime image ships no compiler; re-add just enough to build the
# extra gem (matches upstream docker/prod/setup/preinstall-common.sh).
USER root
RUN apt-get update -qq \
 && apt-get install -yq --no-install-recommends \
      build-essential libssl-dev libyaml-dev libpq-dev libclang-dev libffi-dev git \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --chown=app:app Gemfile.plugins /app/Gemfile.plugins
COPY patches/0001-ical-vtodo-export.patch /tmp/ical-vtodo-export.patch

# Backport of the opt-in VTODO export for calendar subscriptions
# (upstream PR: https://github.com/opf/openproject/pull/27337).
# Remove this layer once the upstream release includes the feature.
RUN cd /app && patch -p1 < /tmp/ical-vtodo-export.patch && rm /tmp/ical-vtodo-export.patch

USER app
# Add the plugin on top of the upstream lockfile (converge, don't re-resolve).
RUN bundle config set frozen false \
 && bundle config set without 'development test' \
 && bundle install --jobs 4 \
 && bundle config set frozen true

# Restore the all-in-one image's runtime user (root). The entrypoint runs
# supervisord as root and checks the external DB via `su postgres -c psql ...`;
# leaving USER=app (set above for bundle install) makes that fail.
USER root
