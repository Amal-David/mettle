import test from 'node:test';
import assert from 'node:assert/strict';
import {createCapture} from '../src/capture.mjs';
import {compileScene,compileTransition} from '../src/compiler.mjs';

const fill=(extra={})=>({type:'SOLID',color:{r:1,g:0,b:0},...extra});
const shape=(id,extra={})=>({id,name:id,type:'RECTANGLE',visible:true,width:40,height:20,relativeTransform:[[1,0,0],[0,1,0]],blendMode:'PASS_THROUGH',
  fills:[fill()],fillGeometry:[{data:'M0 0L40 0L40 20L0 20L0 0Z',windingRule:'NONZERO'}],children:[],effects:[],...extra});
const frame=(id,children,extra={})=>shape(id,{type:'FRAME',fills:[],children,...extra});
const codes=(document,severity='error')=>document.diagnostics.filter(d=>d.severity===severity).map(d=>d.code);
const find=(node,id)=>node.id===id?node:node.children.map(c=>find(c,id)).find(Boolean);
const blend=(document,id)=>find(document.scenes[0].root,id).blend;

test('every Figma blend mode reaches the player, in a version older players refuse',()=>{
  const document=compileScene(frame('root',[shape('a',{blendMode:'LINEAR_BURN'})]));
  assert.deepEqual(codes(document),[]);assert.equal(document.version,7);assert.equal(blend(document,'a'),'linearBurn');
  assert.deepEqual(codes(compileScene(frame('root',[shape('a',{blendMode:'OTHER'})]))),['NODE_BLEND']);
  assert.deepEqual(codes(compileScene(frame('root',[shape('a',{fills:[fill({blendMode:'OTHER'})]})]))),['PAINT_BLEND']);
});
test('a Normal layer keeps blends inside it to itself, a pass-through one does not',()=>{
  const inside=(blendMode,child)=>compileScene(frame('root',[frame('box',[frame('inner',[child])],{blendMode})]));
  const multiply=shape('a',{blendMode:'MULTIPLY'});
  assert.equal(blend(inside('NORMAL',multiply),'box'),'normal');
  assert.equal(blend(inside('PASS_THROUGH',multiply),'box'),undefined);
  assert.equal(blend(inside('NORMAL',shape('a',{fills:[fill({blendMode:'SCREEN'})]})),'box'),'normal');
  const plain=inside('NORMAL',shape('a'));
  assert.equal(blend(plain,'box'),undefined);assert.equal(plain.version,2,'a scene without blends keeps the oldest version');
});
test('fills and shadows carry their own blend mode',()=>{
  const effects=[{type:'DROP_SHADOW',visible:true,radius:4,spread:0,color:{r:0,g:0,b:0,a:1},offset:{x:0,y:2},blendMode:'MULTIPLY'}];
  const document=compileScene(frame('root',[shape('a',{fills:[fill(),fill({blendMode:'OVERLAY'})],effects})])),a=find(document.scenes[0].root,'a');
  assert.deepEqual(a.draws.map(d=>d.paint.blend),[undefined,'overlay']);assert.equal(a.shadows[0].blend,'multiply');assert.equal(document.version,7);
});
test('a mask’s own blend mode is left out, as in Figma',()=>{
  const document=compileScene(frame('root',[shape('m',{isMask:true,maskType:'ALPHA',blendMode:'MULTIPLY'}),shape('b')]));
  assert.equal(blend(document,'m'),undefined);assert.equal(document.version,6);
});
test('a blended layer exported alone says that its blend is left out',()=>{
  const document=compileScene(shape('a',{blendMode:'MULTIPLY'}));
  assert.deepEqual(codes(document,'warning'),['BLEND_ALONE']);assert.equal(document.scenes[0].root.blend,undefined);assert.equal(document.version,2);
});
test('a transition keeps a blend mode but refuses to change it',()=>{
  const state=(blendMode,x=0)=>frame('root',[shape('a',{blendMode,relativeTransform:[[1,0,x],[0,1,0]]})]);
  const moved=compileTransition(state('SCREEN'),state('SCREEN',9));
  assert.deepEqual(codes(moved),[]);assert.equal(moved.version,7);
  assert.deepEqual(codes(compileTransition(state('SCREEN'),state('MULTIPLY'))),['TRANSITION_BLEND']);
  const paint=blendMode=>frame('root',[shape('a',{fills:[fill({blendMode})]})]);
  assert.deepEqual(codes(compileTransition(paint('SCREEN'),paint('MULTIPLY'))),['TRANSITION_BLEND']);
});
test('a plain rectangle as a luminance mask warns that Figma may ignore its brightness',()=>{
  const warnings=extra=>codes(compileScene(frame('root',[shape('m',{isMask:true,maskType:'LUMINANCE',...extra}),shape('b')])),'warning');
  const white=opacity=>[{type:'SOLID',color:{r:1,g:1,b:1},opacity}];
  assert.deepEqual(warnings({}),['MASK_LUMINANCE_PLAIN']);assert.deepEqual(warnings({fills:white(.5)}),['MASK_LUMINANCE_PLAIN']);
  assert.deepEqual(warnings({fills:white(1)}),[]);assert.deepEqual(warnings({maskType:'ALPHA'}),[]);
  assert.deepEqual(warnings({fillGeometry:[{data:'M40 10C40 15 30 20 20 20Z',windingRule:'NONZERO'}]}),[]);
});
test('the plugin reads blend modes',async()=>{
  const {captureNode}=createCapture({mixed:Symbol()});
  const effects=[{type:'DROP_SHADOW',visible:true,radius:4,spread:0,color:{r:0,g:0,b:0,a:1},offset:{x:0,y:2},blendMode:'MULTIPLY'}];
  const source=shape('a',{blendMode:'COLOR_DODGE',fills:[fill({blendMode:'OVERLAY'})],effects});
  const document=compileScene(await captureNode(frame('root',[source]),{includeMotion:false})),a=find(document.scenes[0].root,'a');
  assert.deepEqual(codes(document),[]);assert.deepEqual([a.blend,a.draws[0].paint.blend,a.shadows[0].blend],['colorDodge','overlay','multiply']);
});
