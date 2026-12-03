/* Flip through a listing's photos right on its card, without opening it.
   Mouse: arrows show on hover. Phone: swipe left or right (the photo follows your finger). Keyboard: Left/Right arrow keys on a focused card.
   Used by the Penn State map (app.js) and the sublets page (sublets.js).
   opts.count(id) -> number of photos; opts.html(id,i) -> <img> (or "no photo" box) for photo i;
   opts.url(id,i) -> photo URL to preload (optional); opts.after(photoEl,id,i) -> extra updates (optional).
   Also: hvSwipe(root,selector,step) adds the same finger-following swipe to any photo area
   (the big photo at the top of a listing, the full-screen photo viewer). */
(function(){
// iPhones only show :active (pressed) styles when the page listens for touches. This empty listener turns them on,
// so tabs, menu links, cards and buttons light up while your finger is on them.
document.addEventListener("touchstart",()=>{},{passive:true});

const ARROW=d=>`<span class="cnav ${d<0?"prev":"next"}" data-dir="${d}" aria-hidden="true"><svg viewBox="0 0 14 14"><path d="${d<0?"M9 2 4 7l5 5":"M5 2l5 5-5 5"}" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg></span>`;
window.hvCardArrows=function(n){return n>1?ARROW(-1)+ARROW(1):""};

const REDUCED=window.matchMedia&&matchMedia("(prefers-reduced-motion: reduce)").matches;
const pic=area=>area.querySelector("img,.nophoto");
/* Swipe through photos with a finger. root: element that stays on the page; selector: the photo area inside it
   (matched from the touched element); step(area,dir): show the next (dir=1) or previous (dir=-1) photo, returns
   false if the area has fewer than 2 photos. Up/down drags still scroll the page. A tap right after a swipe is ignored. */
window.hvSwipe=function(root,selector,step){
  let area=null,el=null,sx=0,sy=0,t0=0,dx=0,axis=null,justSwiped=false;
    const move=(e,x,ms)=>{if(!e)return;e.style.transition=ms?`transform ${ms}ms ease-out`:"none";e.style.transform=x?`translateX(${x}px)`:""};
  root.addEventListener("touchstart",e=>{
    area=e.touches.length===1?e.target.closest(selector):null;
    if(area&&!root.contains(area))area=null;
    if(!area)return;
    const t=e.touches[0];sx=t.clientX;sy=t.clientY;t0=Date.now();dx=0;axis=null;el=pic(area);
  },{passive:true});
  root.addEventListener("touchmove",e=>{
    if(!area)return;const t=e.touches[0];dx=t.clientX-sx;const dy=t.clientY-sy;
    if(!axis&&(Math.abs(dx)>8||Math.abs(dy)>8))axis=Math.abs(dx)>Math.abs(dy)?"x":"y";
    if(axis==="x"&&!REDUCED)move(el,dx,0);
  },{passive:true});
  const end=()=>{
    if(!area)return;const a=area,from=el;area=null;el=null;
    if(axis!=="x"){move(from,0,0);return}
    const fast=Math.abs(dx)>20&&Date.now()-t0<250;
    if(Math.abs(dx)<50&&!fast){move(from,0,180);return}
    justSwiped=true;setTimeout(()=>{justSwiped=false},400);
    const dir=dx<0?1:-1,w=a.getBoundingClientRect().width||300;
    if(REDUCED){step(a,dir);return}
    // slide the old photo off, then slide the new one in from the other side
    move(from,-dir*w,160);
    setTimeout(()=>{
      if(step(a,dir)===false){move(pic(a),0,180);return}
      const nu=pic(a);move(nu,dir*w*.6,0);nu&&nu.offsetWidth;move(nu,0,200);
      setTimeout(()=>move(nu,0,0),220);
    },150);
  };
  root.addEventListener("touchend",end,{passive:true});
  root.addEventListener("touchcancel",()=>{if(area){move(el,0,180);area=null;el=null}},{passive:true});
  // the tap that ends a swipe should not also open the listing or the photo viewer
  root.addEventListener("click",e=>{if(justSwiped&&e.target.closest(selector)){justSwiped=false;e.preventDefault();e.stopPropagation()}},true);
};

window.hvCardPhotos=function(grid,opts){
  const pos=new Map(); // card id -> current photo index (kept across re-renders of the same card)
  function step(card,dir){
    const id=card.dataset.id,n=opts.count(id);if(n<2)return false;
    const i=((pos.get(id)||0)+dir+n)%n;pos.set(id,i);
    const ph=card.querySelector(".photo");if(!ph)return false;
    ph.querySelector("img,.nophoto")?.remove();
    ph.insertAdjacentHTML("afterbegin",opts.html(id,i));
    const c=ph.querySelector(".count");if(c)c.textContent=`${i+1} / ${n}`;
    if(opts.after)opts.after(ph,id,i);
    preload(id,(i+dir+n)%n);
  }
  function preload(id,i){if(!opts.url)return;const u=opts.url(id,i);if(u){const im=new Image();im.referrerPolicy="no-referrer";im.src=u}}
  // new list rendered: cards start back on their first photo
  grid.hvResetPhotos=()=>pos.clear();
  // arrows: handle in the capture phase so the click never reaches the "open listing" handler
  grid.addEventListener("click",e=>{
    const a=e.target.closest(".cnav");if(!a)return;
    e.preventDefault();e.stopPropagation();
    step(a.closest(".card"),+a.dataset.dir);
  },true);
  // load the second photo as soon as a mouse or finger lands on a card, so the first flip is instant
  const warm=e=>{const c=e.target.closest(".card");if(!c||c.dataset.pre)return;c.dataset.pre=1;if(opts.count(c.dataset.id)>1)preload(c.dataset.id,1)};
  grid.addEventListener("mouseover",warm);
  grid.addEventListener("touchstart",warm,{passive:true});
  grid.addEventListener("keydown",e=>{
    if(e.key!=="ArrowLeft"&&e.key!=="ArrowRight")return;
    const c=e.target.closest(".card");if(!c||opts.count(c.dataset.id)<2)return;
    e.preventDefault();step(c,e.key==="ArrowLeft"?-1:1);
  });
  // swipe on touch screens
  window.hvSwipe(grid,".photo.multi",(ph,dir)=>step(ph.closest(".card"),dir));
};
})();
