# Site PCCS for offline Intel TDX attestation

Offline mode does not run a PCCS inside the guest. The host and the guest
both fetch collateral from one site PCCS. That service is Intel's
`sgx-dcap-pccs`, installed and operated outside this repository. The trust
anchor stays the Intel-signed PCK certificate and TCB info.

The host registration path uses `CachingFillMode` `LAZY`. Package
`sgx-dcap-pccs` 1.28 on Ubuntu 26.04 completed registration and served a
certificate chain with no changes to Intel's JavaScript.

The site service used for the hardware trial was package
`sgx-dcap-pccs` 1.27.101.1 on Ubuntu 22.04, with `CachingFillMode` `REQ`,
`hosts` `0.0.0.0`, `HTTPS_PORT` `8081`, and Node.js 22. The jammy package
pulls in Node.js 12, which cannot run this PCCS. Three defects in the 1.27
REQ package had to be patched on the machine. None of them are in this
repository, and none of them were needed for the 1.28 LAZY host.

## Keep the TCB object

`services/logic/commonCacheLogic.js` drops `tcb` while decoding PCK
certificates. Intel's current "Not available" entries then fail in
`getRawCpuSvnFromTcb` with `Cannot read properties of undefined (reading
'sgxtcbcomp01svn')`, and platform registration returns HTTP 500.

Keep the field:

```javascript
const decodedCerts = pckcerts.map(cert => ({
    tcb:      cert.tcb,
    tcbm:     cert.tcbm.toUpperCase(),
    pck_cert: decodeURIComponent(cert.cert)
}));
```

## Accept the current TCB component shape

`services/caching_modes/cachingMode.js` function `getRawCpuSvnFromTcb`
reads the flat fields `sgxtcbcomp01svn` through `sgxtcbcomp16svn`. Current
Intel responses put the same values in `tcb.sgxtcbcomponents`, an array of
`{ svn }`. Keeping `tcb` is not enough: the function still crashes on the
flat fields. Handle the array first and leave the flat fields for older
responses:

```javascript
function getRawCpuSvnFromTcb(tcb) {
    if (Array.isArray(tcb && tcb.sgxtcbcomponents)) {
        return tcb.sgxtcbcomponents.map((component) => intToHex(component.svn)).join("");
    }
    return (
        intToHex(tcb.sgxtcbcomp01svn) +
        // ...the existing 16 components
    );
}
```

After both changes, registration returns "the data has been sent to cache
server successfully" and `/pckcert` returns HTTP 200.

## Fetch a missing CRL in REQ mode

`ReqCachingMode` does not override `getCrlFromPCS`. The base class answers
`/sgx/certification/v4/crl?uri=` with HTTP 404 `NO_CACHE` until something
else has filled that cache. Quote verification then fails with return code
57371. `LAZY` already fetches the CRL on demand. Give `ReqCachingMode` the
same method, next to its existing `isRefreshable`:

```javascript
async getCrlFromPCS(uri) {
    return await CommonCacheLogic.getCrlFromPCS(uri);
}
```

Restart `pccs` after the edit. The CRL URL then returns HTTP 200.
`rootcacrl` and `pckcrl` can still 404 before the first cache fill; that is
the unpatched package's normal empty-cache answer.

## Empty PCS subscription header

Anonymous access to Intel PCS does not use an API key. Package 1.27 still
sends an empty `Ocp-Apim-Subscription-Key` from `pcs_client/pcs_client.js`
when `ApiKey` is empty, and Intel answers HTTP 401. Omit the header when
the key is empty. Package 1.28 on the host did not need this change.
