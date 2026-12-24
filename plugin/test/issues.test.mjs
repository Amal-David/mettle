import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFileSync,readdirSync} from 'node:fs';
import {createCapture} from '../src/capture.mjs';
import {compileScene} from '../src/compiler.mjs';
import {makeCapture,compileCapture,listIssues} from '../src/export.mjs';

const shape=(id,extra={})=>({id,name:`Layer ${id}`,type:'RECTANGLE',visible:true,width:40,height:20,
  relativeTransform:[[1,0,0],[0,1,0]],fills:[{type:'SOLID',color:{r:1,g:0,b:0}}],
  fillGeometry:[{data:'M0 0H40V20H0Z',windingRule:'NONZERO'}],children:[],...extra});
const codes=(source,severity)=>compileScene(source).diagnostics.filter(d=>d.severity===severity).map(d=>d.code);
const turned={type:'FIXED_ORDER',translateZ:0,rotateX:0,rotateY:45,rotateZ:0};
const capture=source=>createCapture({mixed:Symbol(),root:{documentColorProfile:'DISPLAY_P3'}}).captureNode(source,{includeMotion:false});

test('enabled 3D blocks export instead of being flattened to the 2D transform',async()=>{
  assert.ok(codes(await capture(shape('a',{transform3d:turned})),'error').includes('TRANSFORM_3D'));
  assert.ok(codes(await capture(shape('a',{scene3d:{perspective:800,preserve3d:true}})),'error').includes('TRANSFORM_3D'));
  for(const flat of [{type:'NONE'},{...turned,visible:false}]) assert.deepEqual(codes(await capture(shape('a',{transform3d:flat})),'error'),[]);
});
test('a host without the 3D beta still exports flat artwork',async()=>{
  const source=shape('a');Object.defineProperty(source,'transform3d',{enumerable:true,get(){throw new Error('beta not enabled');}});
  assert.deepEqual(codes(await capture(source),'error'),[]);
});
test('repeating transform groups block export because only their original layers would be drawn',()=>{
  assert.ok(codes(shape('a',{type:'TRANSFORM_GROUP'}),'error').includes('TRANSFORM_GROUP'));
});
test('Display P3 documents warn that colors are rendered as sRGB',async()=>{
  assert.ok(codes(await capture(shape('a')),'warning').includes('COLOR_PROFILE'));
});

const animated=(...easings)=>shape('a',{animations:{OPACITY:{baseValue:{type:'FLOAT',value:1},timelineDuration:2,
  tracks:[{id:'t',keyframeOperation:'SET',keyframes:easings.map((type,i)=>({timelinePosition:i,easing:{type},value:{type:'FLOAT',value:i/2}}))}]}}});
test('tracks whose keyframes use different easings warn that segment timing is unverified',()=>{
  assert.ok(codes(animated('LINEAR','HOLD','EASE_OUT'),'warning').includes('MIXED_EASING'));
  assert.ok(!codes(animated('EASE_OUT','EASE_OUT','EASE_OUT'),'warning').includes('MIXED_EASING'));
});

test('issues name their layers, merge repeats, and put blocking problems first',()=>{
  const shadow={effects:[{type:'DROP_SHADOW',visible:true}]};
  const source=makeCapture([shape('root',{type:'FRAME',layoutMode:'VERTICAL',children:[shape('a',shadow),shape('b',shadow)]})],{mode:'static'});
  const issues=listIssues(compileCapture(source),source);
  assert.equal(issues[0].code,'EFFECTS');
  assert.deepEqual(issues[0].layers,[{id:'a',name:'Layer a'},{id:'b',name:'Layer b'}]);
  assert.equal(issues.at(-1).severity,'info');
});
test('every error and warning the exporter can raise tells the designer what to do',()=>{
  const informational=['LAYOUT_SNAPSHOT','TEXT_OUTLINED','TEXT_SOURCE_OUTLINES','SOURCE_TRANSITION'];
  const directory=new URL('../src/',import.meta.url),raised=new Set();
  for(const file of readdirSync(directory)) for(const match of readFileSync(new URL(file,directory),'utf8').matchAll(/(?:report\((?:'(?:error|warning|info)',)?|code:)'([A-Z][A-Z_0-9]+)'/g)) raised.add(match[1]);
  assert.ok(raised.size>40);
  for(const code of raised) if(!informational.includes(code)) {
    assert.ok(listIssues({diagnostics:[{severity:'error',code,nodeID:'',message:''}]},{nodes:[]})[0].fix,`${code} has no fix`);
  }
});

test('re-inspecting exports the original frame even while a problem layer is selected',async()=>{
  const child=shape('child'),root=shape('root',{type:'FRAME',children:[child]}),messages=[];
  const nodes={root,child};
  const figma={mixed:Symbol(),root:{name:'Test'},showUI(){},currentPage:{selection:[child]},
    async getNodeByIdAsync(id){return nodes[id]??null;},ui:{postMessage:message=>messages.push(message)}};
  vm.runInNewContext(readFileSync(new URL('../code.js',import.meta.url),'utf8'),{figma,__html__:''});
  await figma.ui.onmessage({type:'export',mode:'static',nodeIDs:['root']});
  assert.equal(messages.find(message=>message.type==='result').source.nodes[0].id,'root');
  assert.equal(figma.currentPage.selection[0],child);
  delete nodes.root;messages.length=0;
  await figma.ui.onmessage({type:'export',mode:'static',nodeIDs:['root']});
  assert.match(messages.find(message=>message.type==='failure').message,/no longer/);
});

test('movement inside a rotated group warns, but not inside an upright one',()=>{
  const move={TRANSLATION_X:{baseValue:{type:'FLOAT',value:0},timelineDuration:1,tracks:[{id:'t',keyframeOperation:'SET',
    keyframes:[0,1].map(time=>({timelinePosition:time,easing:{type:'LINEAR'},value:{type:'FLOAT',value:time*9}}))}]}};
  const inside=relativeTransform=>shape('frame',{type:'FRAME',children:[shape('group',{type:'GROUP',relativeTransform,fills:[],children:[shape('moving',{animations:move})]})]});
  assert.ok(codes(inside([[0,-1,50],[1,0,0]]),'warning').includes('GROUP_MOTION_AXES'));
  assert.ok(!codes(inside([[1,0,50],[0,1,0]]),'warning').includes('GROUP_MOTION_AXES'));
});
