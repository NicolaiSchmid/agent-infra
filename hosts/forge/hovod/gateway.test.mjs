import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { test } from 'node:test';

test('gateway preserves SigV4 and confines anonymous playback to read-only prefixes', async () => {
  const servers = [];
  let gateway;
  const upstream = async name => {
    const server = http.createServer((req,res) => {
      res.setHeader('content-type','application/json');
      res.end(JSON.stringify({name, url:req.url, host:req.headers.host, method:req.method}));
    }).listen(0,'127.0.0.1');
    servers.push(server);
    await once(server,'listening');
    return server.address().port;
  };
  try {
    const api = await upstream('api'), s3 = await upstream('s3'), web = await upstream('web');
    gateway = spawn(process.execPath,[new URL('./gateway.mjs',import.meta.url).pathname],{env:{
      ...process.env, HOVOD_API_PORT:String(api),HOVOD_S3_PORT:String(s3),HOVOD_WEB_PORT:String(web),
      HOVOD_GATEWAY_PORT:'0', S3_BUCKET:'hovod-vod', APP_URL:'https://hovod.example.ts.net',HOVOD_STATE:''
    },stdio:['ignore','pipe','inherit']});
    // Ask the process which ephemeral port it bound, avoiding port races.
    let output='';
    const port = await new Promise((resolve,reject) => {
      gateway.stdout.on('data',data=>{output+=data;const m=output.match(/127\.0\.0\.1:(\d+)/);if(m)resolve(Number(m[1]));});
      gateway.on('exit',code=>reject(new Error(`gateway exited: ${code}`)));
    });
    const request = (path, method='GET') => new Promise((resolve,reject) => {
      const req=http.request({host:'127.0.0.1',port,path,method},res=>{
        let body='';res.on('data',chunk=>body+=chunk);res.on('end',()=>resolve({status:res.statusCode,body}));
      });req.on('error',reject);req.end();
    });
    let result=await request('/hovod-vod/sources/a/input.mp4?X-Amz-Signature=synthetic','PUT');
    assert.deepEqual(JSON.parse(result.body),{name:'s3',url:'/hovod-vod/sources/a/input.mp4?X-Amz-Signature=synthetic',host:'hovod.example.ts.net',method:'PUT'});
    result=await request('/vod/playback/a/240p/segment_000.ts');
    assert.equal(JSON.parse(result.body).host,'hovod-vod.web.hovod.invalid');
    assert.equal(JSON.parse(result.body).url,'/playback/a/240p/segment_000.ts');
    assert.equal(JSON.parse((await request('/v1/assets')).body).name,'api');
    assert.equal((await request('/vod/sources/a/input.mp4')).status,403);
    assert.equal((await request('/vod/playback/a/master.m3u8','PUT')).status,403);
    assert.equal((await request('/vod/playback/a/%2e%2e/%2e%2e/sources/input.mp4')).status,400);
    assert.equal((await request('/hovod-vod/','DELETE')).status,405);
  } finally {
    gateway?.kill('SIGTERM');
    if(gateway && gateway.exitCode===null) await once(gateway,'exit');
    await Promise.all(servers.map(server=>new Promise(resolve=>server.close(resolve))));
  }
});
