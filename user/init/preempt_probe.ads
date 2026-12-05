with Sysapi;
package Preempt_Probe is
   procedure Main (Argument : Sysapi.Word)
     with Export, Convention => C, External_Name => "preempt_probe_entry", No_Return;
   procedure Shared_Main (Argument : Sysapi.Word)
     with Export, Convention => C, External_Name => "shared_preempt_probe_entry", No_Return;
end Preempt_Probe;
