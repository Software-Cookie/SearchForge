"""JSON and zip helpers for deploy.sh (kept in Python so Windows quoting never bites).

    package.py <out>                     Lambda zip + UI files from <out>/pkg/app.jar
    package.py --env <file>              Lambda environment variables
    package.py --headers <file>          CloudFront response headers policy
    package.py --distribution <file> <s3 host> <s3 oac> <lambda host> <lambda oac> <policy> <tag>
"""
import json
import os
import sys
import zipfile

# Same policy the API sends (SecurityHeadersFilter.CSP); the UI is now served by CloudFront.
CSP = ("default-src 'self'; script-src 'self'; style-src 'self'; "
       "img-src 'self' data: https:; font-src 'self'; connect-src 'self'; "
       "object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")


def package(out):
    static = "BOOT-INF/classes/static/"
    with zipfile.ZipFile(f"{out}/pkg/app.jar") as jar:  # the UI exactly as it was built
        for name in jar.namelist():
            if name.startswith(static) and not name.endswith("/"):
                dst = os.path.join(out, "ui", name[len(static):])
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                with open(dst, "wb") as f:
                    f.write(jar.read(name))
    with zipfile.ZipFile(f"{out}/lambda.zip", "w", zipfile.ZIP_DEFLATED) as z:
        for root, _, files in os.walk(f"{out}/pkg"):
            for f in files:
                path = os.path.join(root, f)
                info = zipfile.ZipInfo(os.path.relpath(path, f"{out}/pkg").replace(os.sep, "/"))
                info.external_attr = (0o755 if f == "run.sh" else 0o644) << 16  # run.sh executable
                info.compress_type = zipfile.ZIP_DEFLATED
                with open(path, "rb") as src:
                    data = src.read()
                if f == "run.sh":
                    data = data.replace(b"\r\n", b"\n")  # CRLF breaks the #! line on Linux
                z.writestr(info, data)


def env():
    variables = {
        "AWS_LAMBDA_EXEC_WRAPPER": "/opt/bootstrap",
        "AWS_LWA_READINESS_CHECK_PATH": "/actuator/health",
        "PORT": "8080",
        "SPRING_PROFILES_ACTIVE": "prod",
        "SEARCHFORGE_INDEX_DIR": "/var/task/index",
        "SEARCHFORGE_PROXY_HOPS": "1",
    }
    for key in ("BRAVE_API_KEY", "SEARXNG_URL"):
        if os.environ.get(key):
            variables[key] = os.environ[key]
    return {"Variables": variables}


def headers():
    return {"Name": "searchforge-security", "SecurityHeadersConfig": {
        "ContentSecurityPolicy": {"Override": True, "ContentSecurityPolicy": CSP},
        "ContentTypeOptions": {"Override": True},
        "FrameOptions": {"Override": True, "FrameOption": "DENY"},
        "ReferrerPolicy": {"Override": True, "ReferrerPolicy": "strict-origin-when-cross-origin"},
        "StrictTransportSecurity": {"Override": True, "AccessControlMaxAgeSec": 31536000,
                                    "IncludeSubdomains": True}},
        "CustomHeadersConfig": {"Quantity": 2, "Items": [
            {"Header": "Permissions-Policy", "Override": True,
             "Value": "camera=(), microphone=(), geolocation=()"},
            {"Header": "Cross-Origin-Opener-Policy", "Override": True, "Value": "same-origin"}]}}


def distribution(s3, s3_oac, fn, fn_oac, policy, tag):
    optimized = "658327ea-f89d-4fab-a63d-7e88639e58f6"        # managed CachingOptimized
    disabled = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad"         # managed CachingDisabled
    all_but_host = "b689b0a8-53d0-40ab-baf2-68738e2966ac"     # AllViewerExceptHostHeader

    def behavior(origin, cache):
        return {"TargetOriginId": origin, "ViewerProtocolPolicy": "redirect-to-https",
                "Compress": True, "CachePolicyId": cache, "ResponseHeadersPolicyId": policy,
                "AllowedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"],
                                   "CachedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"]}}}

    api = behavior("api", disabled)
    api.update(PathPattern="/api/*", OriginRequestPolicyId=all_but_host)
    return {
        "CallerReference": f"searchforge-{tag}", "Comment": "searchforge", "Enabled": True,
        "DefaultRootObject": "index.html", "PriceClass": "PriceClass_200",
        "HttpVersion": "http2and3",
        "Origins": {"Quantity": 2, "Items": [
            {"Id": "ui", "DomainName": s3, "OriginAccessControlId": s3_oac,
             "S3OriginConfig": {"OriginAccessIdentity": ""}},
            {"Id": "api", "DomainName": fn, "OriginAccessControlId": fn_oac,
             "CustomOriginConfig": {"HTTPPort": 80, "HTTPSPort": 443,
                                    "OriginProtocolPolicy": "https-only",
                                    "OriginSslProtocols": {"Quantity": 1, "Items": ["TLSv1.2"]},
                                    "OriginReadTimeout": 30}}]},
        "DefaultCacheBehavior": behavior("ui", optimized),
        "CacheBehaviors": {"Quantity": 1, "Items": [api]},
    }


def write(path, data):
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f)


if __name__ == "__main__":
    args = sys.argv[1:]
    if args[0] == "--env":
        write(args[1], env())
    elif args[0] == "--headers":
        write(args[1], headers())
    elif args[0] == "--distribution":
        write(args[1], distribution(*args[2:8]))
    else:
        package(args[0])
