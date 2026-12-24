import test from 'node:test';
import assert from 'node:assert/strict';
import {createCapture} from '../src/capture.mjs';
import {compileScene,compileTransition} from '../src/compiler.mjs';

const effect=(extra={})=>({type:'DROP_SHADOW',visible:true,blendMode:'NORMAL',color:{r:0,g:0,b:0,a:.5},offset:{x:2,y:4},radius:8,spread:0,showShadowBehindNode:false,...extra});
const shape=(extra={})=>({id:'a',name:'a',type:'RECTANGLE',visible:true,width:40,height:20,relativeTransform:[[1,0,0],[0,1,0]],
  fills:[{type:'SOLID',color:{r:1,g:0,b:0}}],fillGeometry:[{data:'M0 0L40 0L40 20L0 20Z',windingRule:'NONZERO'}],children:[],effects:[effect()],...extra});
const errors=document=>document.diagnostics.filter(d=>d.severity==='error').map(d=>d.code);

test('scenes with shadows use a version that older players refuse',()=>{
  const document=compileScene(shape());
  assert.equal(document.version,3);assert.deepEqual(errors(document),[]);
  assert.deepEqual(document.scenes[0].root.shadows,[{kind:'drop',color:{r:0,g:0,b:0,a:.5},offset:{x:2,y:4},radius:8,hiddenBehindLayer:true}]);
  assert.equal(compileScene(shape({effects:[effect({visible:false})]})).version,2);
});
test('shadow features without a Figma reference block the export',()=>{
  assert.deepEqual(errors(compileScene(shape({effects:[effect({blendMode:'MULTIPLY'})]}))),['SHADOW_BLEND']);
  assert.deepEqual(errors(compileScene(shape({effects:[{type:'LAYER_BLUR',visible:true,radius:4}]}))),['EFFECTS']);
  for(const extra of [{type:'STAR'},{cornerSmoothing:.6},{fills:[]},{type:'FRAME'},{strokes:[{type:'SOLID',color:{r:0,g:0,b:0}}],strokeAlign:'CENTER',strokeGeometry:[{data:'M0 0L1 0L1 1Z',windingRule:'NONZERO'}]}]) {
    assert.deepEqual(errors(compileScene(shape({...extra,effects:[effect({spread:3})]}))),['SHADOW_SPREAD'],JSON.stringify(extra));
  }
});
test('shrinking a pill keeps it a pill, and a lone corner that no longer fits is reported',()=>{
  const radii=value=>({topLeftRadius:value,topRightRadius:value,bottomRightRadius:value,bottomLeftRadius:value});
  const pill=compileScene(shape({...radii(999),effects:[effect({spread:-4})]}));
  assert.deepEqual(errors(pill),[]);assert.ok(pill.scenes[0].root.shadows[0].contour[0].data.startsWith('M10 4 L30 4'));
  assert.deepEqual(errors(compileScene(shape({topLeftRadius:20,effects:[effect({spread:-6})]}))),['SHADOW_SPREAD']);
});
test('spread reads the corner radii it needs from Figma',async()=>{
  const mixed=Symbol(),node=shape({effects:[effect({spread:10})],topLeftRadius:4,strokeWeight:mixed});
  const source=await createCapture({mixed}).captureNode(node,{includeMotion:false});
  const [{data}]=compileScene(source).scenes[0].root.shadows[0].contour;
  // 4 grows to 14; the three sharp corners stay sharp.
  assert.ok(data.startsWith('M4 -10 L50 -10 C50 -10 50 -10 50 -10 L50 30'),data);
});
test('a shadow that changes between two states is reported instead of frozen',()=>{
  const a=shape(),b=shape({effects:[effect({radius:20})]});
  assert.deepEqual(errors(compileTransition(a,b)),['TRANSITION_SHADOW']);
  assert.equal(compileTransition(a,a).version,3);
});
