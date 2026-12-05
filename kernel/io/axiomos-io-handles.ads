with AxiomOS.Storage;
package AxiomOS.IO.Handles with Preelaborate is
   function Resolve (Table : Handle_Table; Value : Handle) return Natural;
   procedure Open (Table : in out Handle_Table; FS : in out VFS.File_System;
                   Path : String; Permissions : Rights;
                   Value : out Handle; Result : out Status;
                   Backend : Storage.Read_Operation := null; Reader : Storage.Read_Operation := null);
   procedure Close (Table : in out Handle_Table; FS : in out VFS.File_System; Value : Handle;
                    Result : out Status);
   procedure Close_All (Table : in out Handle_Table; FS : in out VFS.File_System);
   -- Duplicates have independent offsets and may only attenuate rights.
   procedure Duplicate (Table : in out Handle_Table; FS : in out VFS.File_System;
                        Source : Handle; Permissions : Rights;
                        Value : out Handle; Result : out Status);
   --  Capability move (ADR-0002 M6): the right travels to a new slot with
   --  unchanged permissions and offset and the source handle is
   --  invalidated. One-shot transfer, unlike the attenuating Duplicate.
   procedure Pass (Table : in out Handle_Table; FS : in out VFS.File_System;
                   Source : Handle; Value : out Handle; Result : out Status);
end AxiomOS.IO.Handles;
