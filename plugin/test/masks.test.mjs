import test from 'node:test';
import assert from 'node:assert/strict';
import {createCapture} from '../src/capture.mjs';
import {compileScene,compileTransition} from '../src/compiler.mjs';

const shape=(id,extra={})=>({id,name:id,type:'RECTANGLE',visible:true,width:40,height:20,relativeTransform:[[1,0,0],[0,1,0]],
  fills:[{type:'SOLID',color:{r:1,g:0,b:0}}],fillGeometry:[{data:'M0 0L40 0L40 20L0 20Z',windingRule:'NONZERO'}],children:[],effects:[],...extra});
const mask=(id,extra={})=>shape(id,{isMask:true,maskType:'ALPHA',...extra});
const holder=(children,extra={})=>shape('root',{type:'FRAME',fills:[],children,...extra});
const errors=document=>document.diagnostics.filter(d=>d.severity==='error').map(d=>d.code);
const masks=document=>document.scenes[0].root.children.map(c=>[c.id,c.mask]);
const effect=type=>[{type,visible:true,blurType:'NORMAL',radius:8,color:{r:0,g:0,b:0,a:1},offset:{x:0,y:2},spread:0,blendMode:'NORMAL'}];

test('a mask covers the layers painted after it, up to the next mask',()=>{
  const document=compileScene(holder([shape('below'),mask('a'),shape('b'),shape('off',{visible:false}),shape('c'),mask('d',{maskType:'LUMINANCE'}),shape('e'),mask('f',{maskType:'VECTOR'})]));
  assert.deepEqual(errors(document),[]);assert.equal(document.version,6);
  assert.deepEqual(masks(document),[['below',undefined],['a',{kind:'alpha',layers:2}],['b',undefined],['c',undefined],['d',{kind:'luminance',layers:1}],['e',undefined],['f',{kind:'vector',layers:0}]]);
});
test('a hidden mask hides nothing but still ends the mask before it',()=>{
  assert.deepEqual(masks(compileScene(holder([mask('a'),shape('b'),mask('off',{visible:false}),shape('c')]))),[['a',{kind:'alpha',layers:1}],['b',undefined],['c',undefined]]);
  assert.equal(compileScene(holder([mask('off',{visible:false}),shape('c')])).version,2);
});
test('a stack painted in reverse is masked in reverse',()=>{
  assert.deepEqual(masks(compileScene(holder([shape('a'),mask('b'),shape('c')],{itemReverseZIndex:true}))),[['c',undefined],['b',{kind:'alpha',layers:1}],['a',undefined]]);
});
test('masks without a Figma reference block the export',()=>{
  assert.deepEqual(errors(compileScene(mask('alone'))),['MASK_ALONE']);
  assert.deepEqual(errors(compileScene(holder([mask('a',{maskType:null}),shape('b')]))),['MASK_TYPE']);
  assert.deepEqual(errors(compileScene(holder([mask('a',{effects:effect('BACKGROUND_BLUR')}),shape('b')]))),['MASK_BACKGROUND_BLUR']);
  assert.deepEqual(errors(compileScene(holder([mask('a',{fills:[],children:[shape('in',{effects:effect('BACKGROUND_BLUR')})]}),shape('b')]))),['MASK_BACKGROUND_BLUR']);
  assert.deepEqual(errors(compileScene(holder([mask('a'),shape('b',{effects:effect('BACKGROUND_BLUR')})]))),[]);
  const photo=(opaque,maskType='ALPHA')=>errors(compileScene({...holder([mask('a',{maskType,fills:[{type:'IMAGE',scaleMode:'FIT',imageHash:'p'}]}),shape('b')]),images:{p:{data:'AAAA',width:10,height:10,opaque}}}));
  assert.deepEqual(photo(true),['MASK_IMAGE'],'Figma masks with the empty bars too');assert.deepEqual(photo(false),[]);assert.deepEqual(photo(true,'VECTOR'),[]);
  for(const type of ['DROP_SHADOW','BACKGROUND_BLUR']) {
    const inside=(maskType,extra={})=>errors(compileScene(holder([shape('card',{type:'FRAME',fills:[],effects:effect(type),children:[mask('a',{maskType}),shape('b')],...extra})])));
    assert.deepEqual(inside('LUMINANCE'),['MASK_LUMINANCE_SHAPE']);assert.deepEqual(inside('ALPHA'),[]);
    assert.deepEqual(inside('LUMINANCE',{clipsContent:true,fills:shape('x').fills}),[],'a filled card has its own shape');
  }
});
test('the first layer over a mask in a see-through group has nothing beneath it',()=>{
  const group=children=>errors(compileScene(holder([shape('group',{fills:[],opacity:.5,children})])));
  assert.deepEqual(group([mask('a'),shape('b',{effects:effect('BACKGROUND_BLUR')})]),[]);
  assert.deepEqual(group([mask('a'),shape('under'),shape('b',{effects:effect('BACKGROUND_BLUR')})]),['BACKGROUND_BLUR_FADE']);
});
test('a transition keeps a mask but refuses to change it',()=>{
  const state=(extra={})=>holder([mask('a',extra),shape('b')]);
  const moved=compileTransition(state(),state({relativeTransform:[[1,0,9],[0,1,0]]}));
  assert.deepEqual(errors(moved),[]);assert.equal(moved.version,6);assert.equal(moved.scenes[0].root.children[0].bindings.length,1);
  assert.deepEqual(errors(compileTransition(state(),state({maskType:'VECTOR'}))),['TRANSITION_MASK']);
});
test('the plugin reads the type of a mask',async()=>{
  const {captureNode}=createCapture({mixed:Symbol()});
  const document=compileScene(await captureNode(holder([mask('a',{maskType:'LUMINANCE'}),shape('b')]),{includeMotion:false}));
  assert.deepEqual(errors(document),[]);assert.equal(document.scenes[0].root.children[0].mask.kind,'luminance');
});
