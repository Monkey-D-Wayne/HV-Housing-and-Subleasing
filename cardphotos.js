/* Flip through a listing's photos right on its card, without opening it.
   Mouse: arrows show on hover. Phone: swipe left or right. Keyboard: Left/Right arrow keys on a focused card.
   Used by the Penn State map (app.js) and the sublets page (sublets.js).
   opts.count(id) -> number of photos; opts.html(id,i) -> <img> (or "no photo" box) for photo i;
   opts.url(id,i) -> photo URL to preload (optional); opts.after(photoEl,id,i) -> extra updates (optional). */
(function(){
const ARROW=d=>`<span class="cnav ${d<0?"prev":"next"}" data-dir="${d}" aria-hidden="true"><svg viewBox="0 0 14 14"><path d="${d<0?"M9 2 4 7l5 5":"M5 2l5 5-5 5"}" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg></span>`;
window.hvCardArrows=function(n){return n>1?ARROW(-1)+ARROW(1):""};
window.hvCardPhotos=function(grid,opts){
  const pos=new Map(); // card id -> current photo index (kept across re-renders of the same card)
  function step(card,dir){
    const id=card.dataset.id,n=opts.count(id);if(n<2)return;
    const i=((pos.get(id)||0)+dir+n)%n;pos.set(id,i);
    const ph=card.querySelector(".photo");if(!ph)return;
    ph.querySelector("img,.nophoto")?.remove();
    ph.insertAdjacentHTML("afterbegin",opts.html(id,i));
    const c=ph.querySelector(".count");if(c)c.textContent=`${i+1} / ${n}`;
    if(opts.after)opts.after(ph,id,i);
    if(opts.url){const nx=opts.url(id,(i+dir+n)%n);if(nx){const im=new Image();im.referrerPolicy="no-referrer";im.src=nx}}
  }
  // new list rendered: cards start back on their first photo
  grid.hvResetPhotos=()=>pos.clear();
  // arrows: handle in the capture phase so the click never reaches the "open listing" handler
  grid.addEventListener("click",e=>{
    if(swiped){swiped=false;if(e.target.closest(".card")){e.preventDefault();e.stopPropagation();return}}
    const a=e.target.closest(".cnav");if(!a)return;
    e.preventDefault();e.stopPropagation();
    step(a.closest(".card"),+a.dataset.dir);
  },true);
  // preload the second photo when the mouse first lands on a card, so the first arrow click is instant
  grid.addEventListener("mouseover",e=>{const c=e.target.closest(".card");if(!c||c.dataset.pre||!opts.url)return;c.dataset.pre=1;if(opts.count(c.dataset.id)>1){const u=opts.url(c.dataset.id,1);if(u){const im=new Image();im.referrerPolicy="no-referrer";im.src=u}}});
  grid.addEventListener("keydown",e=>{
    if(e.key!=="ArrowLeft"&&e.key!=="ArrowRight")return;
    const c=e.target.closest(".card");if(!c||opts.count(c.dataset.id)<2)return;
    e.preventDefault();step(c,e.key==="ArrowLeft"?-1:1);
  });
  // swipe on touch screens
  let sx=0,sy=0,card=null,swiped=false;
  grid.addEventListener("touchstart",e=>{const p=e.target.closest(".photo.multi");card=p?p.closest(".card"):null;if(!card)return;const t=e.touches[0];sx=t.clientX;sy=t.clientY},{passive:true});
  grid.addEventListener("touchend",e=>{if(!card)return;const t=e.changedTouches[0],dx=t.clientX-sx,dy=t.clientY-sy;
    if(Math.abs(dx)>40&&Math.abs(dx)>Math.abs(dy)*1.5){swiped=true;step(card,dx<0?1:-1);setTimeout(()=>{swiped=false},400)}
    card=null},{passive:true});
};
})();
