with Sysapi;
package Block_Wait_Probe is
   function Open_File return Sysapi.Word;
   function Check_Read (File : Sysapi.Word) return Sysapi.Word;
   procedure Main (Peer : Sysapi.Word)
     with Export, Convention => C, External_Name => "block_wait_probe_entry", No_Return;
end Block_Wait_Probe;
