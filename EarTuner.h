// Blind ear tuning. Each round changes one control on a hidden copy of your sound, and
// your pick decides whether the change stays. Afterwards a blind check shows whether you
// really prefer the result to Original and Classic. Pure logic: no audio, no interface.
#ifndef EARTUNER_H
#define EARTUNER_H
#include "Engine2.h"

enum { EAR_IDLE, EAR_TUNE, EAR_PROOF, EAR_DONE };
enum { EAR_SAME = 0 };                                   // otherwise the vote is 1 or 2
enum { EAR_DIMS = 6, EAR_STEP = 35, EAR_PROOFS = 6 };
// Song balance and Low-volume fullness are left out: one song at one volume can't judge them.
static const int earDims[EAR_DIMS]={P_WARM,P_WIDTH,P_FULL,P_VOICE,P_AIR,P_SMOOTH};
typedef struct {
  int stage,best[P_N],cand[P_N];
  int k,dir,step,wins,flipped,pass,round,changed[EAR_DIMS];
  int candFirst;                                         // the candidate is button 1
  int proof,proofOrder[EAR_PROOFS],hits[2],ties;         // [0] against Original, [1] Classic
} EarTuner;

static int earClamp(int v){return v<0?0:v>100?100:v;}
static int earPropose(EarTuner *t){                      // 1 when this move is possible
  int d=earDims[t->k],v=earClamp(t->best[d]+t->dir*t->step);
  if(abs(v-t->best[d])<t->step/2)return 0;               // too close to the end to hear
  memcpy(t->cand,t->best,sizeof t->cand); t->cand[d]=v; return 1;
}
static void earStartDim(EarTuner *t){
  for(;;t->k++){
    if(t->k==EAR_DIMS){
      if(t->pass==1){t->stage=EAR_PROOF;return;}
      t->pass=1; t->k=0;                                 // refine only what you changed
    }
    if(t->pass==1&&!t->changed[t->k])continue;
    t->step=t->pass?EAR_STEP/2:EAR_STEP; t->wins=t->flipped=0;
    t->dir=t->best[earDims[t->k]]>60?-1:1;
    if(earPropose(t))return;
    t->dir=-t->dir; t->flipped=1;
    if(earPropose(t))return;
  }
}
static void earBegin(EarTuner *t,const int start[P_N],unsigned seed){
  memset(t,0,sizeof *t); memcpy(t->best,start,sizeof t->best);
  t->stage=EAR_TUNE; t->round=1; t->candFirst=seed&1; earStartDim(t);
  for(int i=0;i<EAR_PROOFS;i++)t->proofOrder[i]=i&1;
  for(int i=EAR_PROOFS-1;i>0;i--){seed=seed*1664525u+1013904223u;int j=(seed>>8)%(i+1),x=t->proofOrder[i];t->proofOrder[i]=t->proofOrder[j];t->proofOrder[j]=x;}
}
static void earFinishTuning(EarTuner *t,int coin){if(t->stage==EAR_TUNE){t->stage=EAR_PROOF;t->candFirst=coin&1;}}
static void earVote(EarTuner *t,int vote,int coin){
  int first=t->candFirst; t->candFirst=coin&1;
  if(t->stage==EAR_PROOF){                               // here "first" means yours is button 1
    if(vote==EAR_SAME)t->ties++; else if((vote==1)==first)t->hits[t->proofOrder[t->proof]]++;
    if(++t->proof==EAR_PROOFS)t->stage=EAR_DONE;
    return;
  }
  if(t->stage!=EAR_TUNE)return;
  t->round++;
  if(vote!=EAR_SAME&&(vote==1)==first){
    memcpy(t->best,t->cand,sizeof t->best); t->changed[t->k]=1;
    if(++t->wins<2&&earPropose(t))return;                // you liked it: try a little further
  } else if(!t->wins&&!t->flipped){
    t->flipped=1; t->dir=-t->dir; if(earPropose(t))return;
  }
  t->k++; earStartDim(t);
}
#endif
