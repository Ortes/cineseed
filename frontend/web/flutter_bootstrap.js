{{flutter_js}}
{{flutter_build_config}}

// No service worker: caching is left to HTTP headers (see server.dart). The
// build still emits flutter_service_worker.js as a worker that unregisters
// itself, so browsers holding an old one drop it on their next update check.
_flutter.loader.load();
