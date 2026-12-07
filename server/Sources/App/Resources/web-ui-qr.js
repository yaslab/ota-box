"use strict";
// QR code generation (byte mode, error-correction level M, versions
// 1-10), implemented here so page tokens and TOTP secrets are never
// sent to an external QR service.
const QR_TABLE=[null,
 {ec:10,blocks:[[1,16]]},{ec:16,blocks:[[1,28]]},{ec:26,blocks:[[1,44]]},
 {ec:18,blocks:[[2,32]]},{ec:24,blocks:[[2,43]]},{ec:16,blocks:[[4,27]]},
 {ec:18,blocks:[[4,31]]},{ec:22,blocks:[[2,38],[2,39]]},
 {ec:22,blocks:[[3,36],[2,37]]},{ec:26,blocks:[[4,43],[1,44]]}];
const QR_ALIGN=[[],[],[6,18],[6,22],[6,26],[6,30],[6,34],[6,22,38],[6,24,42],[6,26,46],[6,28,50]];
const QR_REMAINDER=[0,0,7,7,7,7,7,0,0,0,0];
const GF_EXP=new Array(512),GF_LOG=new Array(256);
{let x=1;for(let i=0;i<255;i++){GF_EXP[i]=x;GF_LOG[x]=i;x<<=1;if(x&0x100)x^=0x11d;}for(let i=255;i<512;i++)GF_EXP[i]=GF_EXP[i-255];}
const gfMul=(a,b)=>a&&b?GF_EXP[GF_LOG[a]+GF_LOG[b]]:0;
function qrEcc(data,degree){
  let poly=[1];
  for(let i=0;i<degree;i++){const next=new Array(poly.length+1).fill(0);
    for(let j=0;j<poly.length;j++){next[j]^=poly[j];next[j+1]^=gfMul(poly[j],GF_EXP[i]);}poly=next;}
  const gen=poly.slice(1),rem=new Array(degree).fill(0);
  for(const b of data){const factor=b^rem.shift();rem.push(0);
    for(let i=0;i<degree;i++)rem[i]^=gfMul(gen[i],factor);}
  return rem;
}
function qrCodewords(bytes,version){
  const spec=QR_TABLE[version];
  const capacity=spec.blocks.reduce((sum,[count,size])=>sum+count*size,0);
  const bits=[];const push=(value,length)=>{for(let i=length-1;i>=0;i--)bits.push((value>>>i)&1);};
  push(0b0100,4);push(bytes.length,version<10?8:16);
  for(const b of bytes)push(b,8);
  if(bits.length>capacity*8)return null;
  push(0,Math.min(4,capacity*8-bits.length));
  while(bits.length%8)bits.push(0);
  const data=[];for(let i=0;i<bits.length;i+=8){let b=0;for(let j=0;j<8;j++)b=(b<<1)|bits[i+j];data.push(b);}
  for(let pad=0xec;data.length<capacity;pad^=0xec^0x11)data.push(pad);
  const blocks=[];let offset=0;
  for(const [count,size] of spec.blocks)for(let i=0;i<count;i++){const block=data.slice(offset,offset+size);offset+=size;blocks.push({data:block,ecc:qrEcc(block,spec.ec)});}
  const out=[];const maxData=Math.max(...blocks.map(b=>b.data.length));
  for(let i=0;i<maxData;i++)for(const b of blocks)if(i<b.data.length)out.push(b.data[i]);
  for(let i=0;i<spec.ec;i++)for(const b of blocks)out.push(b.ecc[i]);
  return out;
}
function qrMatrix(text){
  const bytes=[...new TextEncoder().encode(text)];
  let version=0,codewords=null;
  for(let v=1;v<=10;v++){codewords=qrCodewords(bytes,v);if(codewords){version=v;break;}}
  if(!version)return null;
  const size=17+4*version;
  const modules=Array.from({length:size},()=>new Array(size).fill(false));
  const isFunction=Array.from({length:size},()=>new Array(size).fill(false));
  const setF=(x,y,dark)=>{if(x>=0&&x<size&&y>=0&&y<size){modules[y][x]=!!dark;isFunction[y][x]=true;}};
  for(let i=0;i<size;i++){setF(6,i,i%2===0);setF(i,6,i%2===0);}
  const finder=(cx,cy)=>{for(let dy=-4;dy<=4;dy++)for(let dx=-4;dx<=4;dx++){
    const dist=Math.max(Math.abs(dx),Math.abs(dy));
    setF(cx+dx,cy+dy,dist!==2&&dist!==4);}};
  finder(3,3);finder(size-4,3);finder(3,size-4);
  const centers=QR_ALIGN[version];
  for(const cy of centers)for(const cx of centers){
    if((cx===centers[0]&&cy===centers[0])||(cx===centers[0]&&cy===centers[centers.length-1])||(cx===centers[centers.length-1]&&cy===centers[0]))continue;
    for(let dy=-2;dy<=2;dy++)for(let dx=-2;dx<=2;dx++)setF(cx+dx,cy+dy,Math.max(Math.abs(dx),Math.abs(dy))!==1);
  }
  const formatBits=mask=>{const data=mask;let rem=data;
    for(let i=0;i<10;i++)rem=(rem<<1)^(((rem>>>9)&1)*0x537);
    return ((data<<10)|rem)^0x5412;};
  const drawFormat=mask=>{const bits=formatBits(mask);const bit=i=>((bits>>>i)&1)!==0;
    for(let i=0;i<=5;i++)setF(8,i,bit(i));
    setF(8,7,bit(6));setF(8,8,bit(7));setF(7,8,bit(8));
    for(let i=9;i<15;i++)setF(14-i,8,bit(i));
    for(let i=0;i<8;i++)setF(size-1-i,8,bit(i));
    for(let i=8;i<15;i++)setF(8,size-15+i,bit(i));
    setF(8,size-8,true);};
  drawFormat(0);
  if(version>=7){let rem=version;
    for(let i=0;i<12;i++)rem=(rem<<1)^(((rem>>>11)&1)*0x1f25);
    const bits=(version<<12)|rem;
    for(let i=0;i<18;i++){const dark=((bits>>>i)&1)!==0;
      setF(size-11+(i%3),Math.floor(i/3),dark);
      setF(Math.floor(i/3),size-11+(i%3),dark);}}
  const dataBits=[];for(const b of codewords)for(let i=7;i>=0;i--)dataBits.push(((b>>>i)&1)!==0);
  for(let i=0;i<QR_REMAINDER[version];i++)dataBits.push(false);
  let bitIndex=0;
  for(let right=size-1;right>=1;right-=2){
    if(right===6)right=5;
    for(let vert=0;vert<size;vert++){
      for(let j=0;j<2;j++){
        const x=right-j;
        const upward=((right+1)&2)===0;
        const y=upward?size-1-vert:vert;
        if(!isFunction[y][x]&&bitIndex<dataBits.length)modules[y][x]=dataBits[bitIndex++];
      }
    }
  }
  const maskBit=(mask,x,y)=>{switch(mask){
    case 0:return (x+y)%2===0;case 1:return y%2===0;case 2:return x%3===0;
    case 3:return (x+y)%3===0;case 4:return (Math.floor(y/2)+Math.floor(x/3))%2===0;
    case 5:return (x*y)%2+(x*y)%3===0;case 6:return ((x*y)%2+(x*y)%3)%2===0;
    default:return ((x+y)%2+(x*y)%3)%2===0;}};
  const penalty=m=>{
    let score=0;
    const lines=[...m,...m[0].map((_,x)=>m.map(row=>row[x]))];
    for(const line of lines){let runColor=line[0],run=1;
      for(let i=1;i<=line.length;i++){
        if(i<line.length&&line[i]===runColor)run++;
        else{if(run>=5)score+=3+(run-5);if(i<line.length){runColor=line[i];run=1;}}}
      const s=line.map(v=>v?"1":"0").join("");
      for(const pattern of ["10111010000","00001011101"]){
        let at=s.indexOf(pattern);while(at>=0){score+=40;at=s.indexOf(pattern,at+1);}}}
    for(let y=0;y<size-1;y++)for(let x=0;x<size-1;x++)
      if(m[y][x]===m[y][x+1]&&m[y][x]===m[y+1][x]&&m[y][x]===m[y+1][x+1])score+=3;
    const dark=m.flat().filter(Boolean).length,total=size*size;
    score+=Math.floor(Math.abs(dark*100/total-50)/5)*10;
    return score;
  };
  let best=null,bestScore=Infinity;
  for(let mask=0;mask<8;mask++){
    const candidate=modules.map(row=>[...row]);
    for(let y=0;y<size;y++)for(let x=0;x<size;x++)
      if(!isFunction[y][x]&&maskBit(mask,x,y))candidate[y][x]=!candidate[y][x];
    // Draw this mask's format bits into the candidate.
    const saved=modules.map(row=>[...row]);
    for(let y=0;y<size;y++)for(let x=0;x<size;x++)modules[y][x]=candidate[y][x];
    drawFormat(mask);
    for(let y=0;y<size;y++)for(let x=0;x<size;x++)candidate[y][x]=modules[y][x];
    for(let y=0;y<size;y++)for(let x=0;x<size;x++)modules[y][x]=saved[y][x];
    const score=penalty(candidate);
    if(score<bestScore){bestScore=score;best=candidate;}
  }
  return best;
}
function drawQR(canvas,text){
  const matrix=qrMatrix(text);
  if(!matrix){canvas.replaceWith(document.createTextNode("QRコードを生成できませんでした"));return;}
  const scale=6,border=4,size=matrix.length;
  canvas.width=canvas.height=(size+border*2)*scale;
  const ctx=canvas.getContext("2d");
  ctx.fillStyle="#fff";ctx.fillRect(0,0,canvas.width,canvas.height);
  ctx.fillStyle="#000";
  for(let y=0;y<size;y++)for(let x=0;x<size;x++)
    if(matrix[y][x])ctx.fillRect((x+border)*scale,(y+border)*scale,scale,scale);
}
function qrHTML(id){return '<canvas class="qr" id="'+id+'" width="240" height="240"></canvas>';}
