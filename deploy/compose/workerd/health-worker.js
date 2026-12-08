export default {
  async fetch() {
    return Response.json({ ok: true, worker: "hello-custom-binding", runtime: "workerd" });
  },
};
