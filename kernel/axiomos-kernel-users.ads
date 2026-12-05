with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.Boot.Protocol;
with AxiomOS.VFS.Mounts;
package AxiomOS.Kernel.Users is
   procedure Run (Info : Boot.Protocol.Boot_Info; Result : out Status);
   procedure Serve (Ready : not null access procedure) with No_Return;
   procedure Edit_File (Action : VFS.Mounts.File_Edit; Path : String;
                        New_Length : U64; Result : out Status);
end AxiomOS.Kernel.Users;
