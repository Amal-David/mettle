import test from 'node:test';
import assert from 'node:assert/strict';
import {compileScene,compileTransition} from '../src/compiler.mjs';

const blur=(extra={})=>({type:'LAYER_BLUR',visible:true,blurType:'NORMAL',radius:8,...extra});
const shape=(extra={})=>({id:'a',name:'a',type:'RECTANGLE',visible:true,width:40,height:20,relativeTransform:[[1,0,0],[0,1,0]],
  fills:[{type:'SOLID',color:{r:1,g:0,b:0}}],fillGeometry:[{data:'M0 0L40 0L40 20L0 20Z',windingRule:'NONZERO'}],children:[],effects:[blur()],...extra});
const errors=document=>document.diagnostics.filter(d=>d.severity==='error').map(d=>d.code);

test('scenes with layer blur use a version that older players refuse',()=>{
  const document=compileScene(shape());
  assert.equal(document.version,5);assert.deepEqual(errors(document),[]);assert.equal(document.scenes[0].root.blur,8);
  for(const unused of [blur({visible:false}),blur({radius:0})]) {
    const plain=compileScene(shape({effects:[unused]}));
    assert.equal(plain.version,2);assert.equal('blur' in plain.scenes[0].root,false);
  }
});
test('blurs without a Figma reference block the export',()=>{
  assert.deepEqual(errors(compileScene(shape({effects:[blur({blurType:'PROGRESSIVE',startRadius:0,startOffset:{x:.5,y:0},endOffset:{x:.5,y:1}})]}))),['BLUR_PROGRESSIVE']);
  assert.deepEqual(errors(compileScene(shape({effects:[blur({type:'BACKGROUND_BLUR'})]}))),['EFFECTS']);
  assert.deepEqual(errors(compileScene(shape({effects:[blur({radius:undefined})]}))),['EFFECTS']);
});
test('a blur that changes between two states is reported instead of frozen',()=>{
  assert.deepEqual(errors(compileTransition(shape(),shape({effects:[blur({radius:2})]}))),['TRANSITION_BLUR']);
  assert.equal(compileTransition(shape(),shape()).version,5);
});
