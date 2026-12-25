import test from 'node:test';
import assert from 'node:assert/strict';
import {createCapture} from '../src/capture.mjs';
import {compileScene,compileTransition} from '../src/compiler.mjs';

const fill=(extra={})=>({type:'IMAGE',visible:true,opacity:1,imageHash:'photo',scaleMode:'FILL',rotation:0,scalingFactor:1,...extra});
const layer=(paint=fill(),extra={})=>({id:'a',name:'a',type:'RECTANGLE',visible:true,width:40,height:20,relativeTransform:[[1,0,0],[0,1,0]],
  fills:[paint],fillGeometry:[{data:'M0 0L40 0L40 20L0 20Z',windingRule:'NONZERO'}],children:[],effects:[],...extra});
const picture=(extra={})=>({data:'AAAA',width:40,height:20,opaque:true,...extra});
const shot=(paint,extra)=>({...layer(paint,extra),images:{photo:picture()}});
const errors=document=>document.diagnostics.filter(d=>d.severity==='error').map(d=>d.code);
const png=colorType=>new Uint8Array([137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,0,2,0,0,0,2,8,colorType,0,0,0,0,0,0,0]);
async function capture(node,bytes,times=1) {
  let reads=0;
  const figma={mixed:Symbol(),base64Encode:value=>Buffer.from(value).toString('base64'),getImageByHash:hash=>({
    getBytesAsync:async()=>{reads++;if(bytes[hash] instanceof Error) throw bytes[hash];return bytes[hash];},getSizeAsync:async()=>({width:2,height:2})})};
  const adapter=createCapture(figma);let source;
  for(let i=0;i<times;i++) source=await adapter.captureNode(node,{includeMotion:false});
  return {source,reads};
}

test('a picture used by two layers and two states is read and stored once',async()=>{
  const {source,reads}=await capture(layer(fill(),{type:'FRAME',children:[layer(fill({scaleMode:'TILE'}),{id:'b'})]}),{photo:png(2)},2);
  const document=compileScene(source),[scene]=document.scenes;
  assert.equal(reads,1);assert.deepEqual(errors(document),[]);assert.equal(document.version,4);
  assert.deepEqual(scene.images,{photo:{data:Buffer.from(png(2)).toString('base64'),width:2,height:2}});
  assert.equal(scene.root.draws[0].paint.image,'photo');assert.equal(scene.root.children[0].draws[0].paint.repeats,true);
});
test('pictures that cannot be read or are not PNG or JPEG block the export once each',async()=>{
  for(const [bytes,code] of [[new Error('offline'),'IMAGE_UNAVAILABLE'],[new Uint8Array([71,73,70,56,57,97]),'IMAGE_FORMAT']]) {
    const document=compileScene((await capture(layer(),{photo:bytes})).source);
    assert.deepEqual(errors(document),[code]);assert.equal(document.version,2);
  }
  assert.deepEqual(errors(compileScene(layer(fill({imageHash:null})))),['IMAGE_UNAVAILABLE']);
});
test('image features without a Figma reference block the export',()=>{
  assert.deepEqual(errors(compileScene(shot(fill({filters:{exposure:.2,contrast:0}})))),['IMAGE_ADJUSTMENTS']);
  assert.deepEqual(errors(compileScene(shot(fill({filters:{exposure:0}})))),[]);
  assert.deepEqual(errors(compileScene(shot(fill(),{type:'TEXT',outlinedText:{width:30,height:12,relativeTransform:[[1,0,0],[0,1,0]],fills:[fill()],fillGeometry:layer().fillGeometry}}))),['IMAGE_TEXT']);
  assert.deepEqual(errors(compileScene(shot(fill({rotation:45})))),['IMAGE_PLACEMENT']);
  assert.deepEqual(errors(compileScene(shot(undefined,{strokes:[fill()],strokeAlign:'CENTER',strokeGeometry:[{data:'M0 0L1 0L1 1Z',windingRule:'NONZERO'}]}))),['IMAGE_STROKE']);
});
test('a shadow is refused only where Figma casts more than the visible photo',async()=>{
  const effects=[{type:'DROP_SHADOW',visible:true,blendMode:'NORMAL',color:{r:0,g:0,b:0,a:.5},offset:{x:0,y:4},radius:8,spread:0,showShadowBehindNode:false}];
  const tall={width:20,height:40,effects};
  assert.deepEqual(errors(compileScene(shot(fill({scaleMode:'FIT'}),tall))),['IMAGE_SHADOW']);
  assert.deepEqual(errors(compileScene(shot(fill(),tall))),[]);
  const frame={...layer(undefined,{type:'FRAME',effects}),fills:[],children:[layer(fill({scaleMode:'FIT'}),{width:20,height:40})],images:{photo:picture()}};
  assert.deepEqual(errors(compileScene(frame)),['IMAGE_SHADOW'],'shadow cast by a parent');
  const card={...frame,clipsContent:true,fills:[{type:'SOLID',color:{r:1,g:1,b:1}}]};
  assert.deepEqual(errors(compileScene(card)),[],'the card already casts there');
  // A PNG that can hold transparency casts from its visible pixels instead.
  const {source}=await capture(layer(fill({scaleMode:'FIT'}),tall),{photo:png(6)});
  assert.deepEqual(errors(compileScene(source)),[]);
});
test('images over the player limits are reported before export',()=>{
  const heavy=extra=>({...layer(),images:{photo:picture(extra)}});
  assert.deepEqual(errors(compileScene(heavy({data:'A'.repeat(29*1024*1024)}))),['IMAGE_BYTES']);
  assert.deepEqual(errors(compileScene(heavy({width:5000,height:100}))),['IMAGE_BYTES'],'too long on one side');
  const many=Array.from({length:5},(_,i)=>'photo'+i);
  const album={...layer(),fills:many.flatMap(hash=>fill({imageHash:hash})),images:Object.fromEntries(many.map(hash=>[hash,picture({width:4096,height:4096})]))};
  assert.deepEqual(errors(compileScene(album)),['IMAGE_BYTES'],'too many pixels together');
});
test('a transition keeps the pictures of both states and refuses to swap one',()=>{
  const a=shot(),b=shot(undefined,{relativeTransform:[[1,0,9],[0,1,0]]});
  assert.deepEqual(errors(compileTransition(a,b)),[]);assert.deepEqual(Object.keys(compileTransition(a,b).scenes[0].images),['photo']);
  const swapped={...layer(fill({imageHash:'other'})),images:{other:picture()}};
  assert.deepEqual(errors(compileTransition(a,swapped)),['TRANSITION_PAINT']);
});
