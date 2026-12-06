with AxiomOS.HAL.CPU;
with AxiomOS.Raw;
with AxiomOS.Sync;
with AxiomOS.SMP.Preemption;
package AxiomOS.SMP.Locks is new AxiomOS.Sync
  (AxiomOS.Raw.Number,
   AxiomOS.HAL.CPU.Compare_Exchange,
   AxiomOS.HAL.CPU.Fetch_Add,
   AxiomOS.HAL.CPU.Pause,
   AxiomOS.SMP.Preemption.Protect_Spin,
   AxiomOS.SMP.Preemption.Unprotect_Spin);
