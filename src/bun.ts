const server = Bun.serve({
  port: 3131,
  routes: {
    "/": new Response("ok"),
    "/api/status": Response.json({ status: "ok", timestamp: Date.now() }),
    "/api/users/:id": (req) => {
      return Response.json({ userId: req.params.id });
    },
  },
  // Fallback handler for any unmatched routes
  fetch(req) {
    return new Response("Not Found", { status: 404 });
  },
});

console.log(`Listening on ${server.url}`);
