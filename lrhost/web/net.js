// fetch that survives being put to sleep: when iOS pauses the app mid-transfer the request fails, so it is simply made again.
export async function get(u,o={},tries=7){for(let k=0;;k++)try{return await fetch(u,o)}catch(x){if(k>=tries-1||!(x instanceof TypeError))throw x;await new Promise(f=>setTimeout(f,Math.min(3000,150*2**k)))}}
/** whole body, retried as one piece */
export async function bytes(u,o={},tries=7){for(let k=0;;k++){const r=await get(u,o,tries);if(!r.ok)throw Error(u.split('?')[0]+' '+r.status);try{return new Uint8Array(await r.arrayBuffer())}catch(x){if(k>=tries-1)throw x;await new Promise(f=>setTimeout(f,300))}}}
