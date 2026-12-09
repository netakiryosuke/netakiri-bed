import cf from "cloudfront";

const STATIC_EXT = /\.(ico|png|jpg|jpeg|gif|svg|webp|woff|woff2|ttf|eot|otf|xml|txt|pdf|html|css|json|map)$/i;
const ATTRIBUTION_PARAMETERS = ["utm_source", "utm_medium", "utm_campaign"];
const MAX_ENCODED_ATTRIBUTION_LENGTH = 64;
const ATTRIBUTION_VALUE = /^[a-z0-9][a-z0-9._~ -]*$/i;
const VIEWER_HEADERS = [
  { name: "referrer_host", header: "referer", pattern: /^https?:\/\/([a-z0-9.-]{1,128})(?::[0-9]+)?(?:[/?#]|$)/i },
  { name: "language", header: "accept-language", pattern: /^([a-z]{1,8}(?:-[a-z0-9]{1,8}){0,3})(?:[;,]|$)/i },
  { name: "fetch_site", header: "sec-fetch-site", pattern: /^(cross-site|same-origin|same-site|none)$/ },
  { name: "fetch_mode", header: "sec-fetch-mode", pattern: /^(navigate|cors|no-cors|same-origin|websocket)$/ },
  { name: "platform", header: "sec-ch-ua-platform", pattern: /^"([a-z0-9 ]{1,24})"$/i },
  { name: "mobile", header: "sec-ch-ua-mobile", pattern: /^\?([01])$/ },
];

function attributionValue(rawValue) {
  if (!rawValue || rawValue.length > MAX_ENCODED_ATTRIBUTION_LENGTH * 3) {
    return;
  }

  let value;
  try {
    value = decodeURIComponent(rawValue.replace(/\+/g, " "));
  } catch (error) {
    if (error instanceof URIError) {
      return;
    }
    throw error;
  }

  if (value === value.trim() && ATTRIBUTION_VALUE.test(value) &&
      encodeURIComponent(value).length <= MAX_ENCODED_ATTRIBUTION_LENGTH) {
    return value;
  }
}

function logViewerContext(request) {
  const data = {};

  ATTRIBUTION_PARAMETERS.forEach((name) => {
    const parameter = request.querystring[name];
    const value = parameter && attributionValue(parameter.value);
    if (value) {
      data[name] = value;
    }
  });

  VIEWER_HEADERS.forEach((field) => {
    const header = request.headers[field.header];
    const match = header && field.pattern.exec(header.value);
    if (match) {
      data[field.name] = field.name === "referrer_host" ? match[1].toLowerCase() : match[1];
    }
  });

  if (Object.keys(data).length > 0) {
    cf.logCustomData(JSON.stringify(data));
  }
}

function handler(event) {
  const request = event.request;
  const uri = request.uri;

  logViewerContext(request);

  if (uri.endsWith("/")) {
    request.uri = uri + "index.html";
  } else if (!STATIC_EXT.test(uri)) {
    // ドット入りのスラグも静的アセットの拡張子に該当しない場合はリライトする。
    request.uri = uri + "/index.html";
  }

  return request;
}
