// Internal extension module: "workerd-operator:hyperdrive-binding" (internal = true)
export default function createHyperdriveBinding(innerEnv) {
  const { meta } = innerEnv;
  const cfg = meta.config || {};
  let connectionString = cfg.connectionString || "";
  let host = cfg.host || "localhost";
  let port = Number(cfg.port || 5432);
  let user = cfg.user || "postgres";
  let password = cfg.password || "";
  let database = cfg.database || "postgres";
  const scheme = cfg.scheme || "postgres";

  if (connectionString) {
    try {
      const parsed = new URL(connectionString);
      if (parsed.hostname) host = parsed.hostname;
      if (parsed.port) port = Number(parsed.port);
      if (parsed.username) user = decodeURIComponent(parsed.username);
      if (parsed.password) password = decodeURIComponent(parsed.password);
      if (parsed.pathname && parsed.pathname.length > 1) database = parsed.pathname.slice(1);
    } catch (_) {}
  } else {
    const auth = password ? encodeURIComponent(user) + ":" + encodeURIComponent(password) : encodeURIComponent(user);
    connectionString = scheme + "://" + auth + "@" + host + ":" + port + "/" + database;
  }

  return Object.freeze({
    id: meta.id || meta.bindingName,
    connectionString,
    host,
    port,
    user,
    password,
    database,
  });
}
